import AppKit
import CoreAudio
import Foundation
import Observation
import IOKit.pwr_mgt

@Observable final class DeckModel {
    let index: Int
    @ObservationIgnored let dsp: DeckDSP
    @ObservationIgnored weak var other: DeckModel?
    /// Fills in rekordbox's grid/cues for tracks loaded from folders or playlists.
    @ObservationIgnored var enrich: ((Track) -> Track)?
    /// Tempo master (set by AppModel).
    var isMaster = false
    @ObservationIgnored var masterDeck: (() -> DeckModel?)?
    @ObservationIgnored var makeMaster: ((Int) -> Void)?
    /// Called once per load after the track has played for 30 s with the fader up.
    @ObservationIgnored var onPlayed: ((Track, Int) -> Void)?
    @ObservationIgnored private var playedSeconds = 0.0
    @ObservationIgnored private var reportedPlayed = false

    var track: Track?
    var waveform: Waveform?
    var loading = false
    var message: String?
    var bpm: Double?
    var firstBeat = 0.0
    var duration = 0.0
    var srcRate = 44_100.0

    var playing = false { didSet { p.pointee.playing = playing } }
    var pitchFader = 0.0           // -1 (top) ... +1 (bottom)
    var rangeIndex = 0
    static let ranges = [0.06, 0.10, 0.16, 1.0]
    var pitch = 0.0 { didSet { p.pointee.pitch = pitch } }
    var syncOn = false
    var quantize = true
    var cuePoint = 0.0
    var hotCues: [Double?] = Array(repeating: nil, count: 8)
    var loopIn: Double?
    var loopOut: Double?
    var loopActive = false { didSet { pushLoop() } }

    var trim = 0.5 { didSet { p.pointee.trim = trim } }
    var eqHigh = 0.5 { didSet { p.pointee.eqHigh = eqHigh } }
    var eqHiMid = 0.5 { didSet { p.pointee.eqHiMid = eqHiMid } }
    var eqLoMid = 0.5 { didSet { p.pointee.eqLoMid = eqLoMid } }
    var eqLow = 0.5 { didSet { p.pointee.eqLow = eqLow } }
    var fader = 1.0 { didSet { p.pointee.fader = fader } }
    var pfl = false { didSet { p.pointee.pfl = pfl } }

    enum PadMode: String, CaseIterable { case hotCue = "HOT CUE", beatLoop = "BEAT LOOP", beatJump = "BEAT JUMP", sampler = "SAMPLER" }
    /// Follows the pad mode chosen on the DDJ (seen from the pads it sends), or picked on screen.
    var padMode: PadMode = .hotCue {
        didSet {
            UserDefaults.standard.set(padMode.rawValue, forKey: "padMode\(index)")
            if !modeFromDevice && oldValue != padMode { onPadModeSelected?(self) }
        }
    }
    /// True while the mode is being set from a DDJ message (so it isn't sent back).
    @ObservationIgnored var modeFromDevice = false
    /// Sends a mode chosen in the app to the DDJ.
    @ObservationIgnored var onPadModeSelected: ((DeckModel) -> Void)?
    func setModeFromDevice(_ m: PadMode) {
        guard padMode != m else { return }
        modeFromDevice = true
        padMode = m
        modeFromDevice = false
    }
    var litPad: Int?
    static let jumpBeats: [Double] = [-1, 1, -2, 2, -4, 4, -8, 8]
    static let jumpBeatsPage2: [Double] = [-16, 16, -32, 32, -64, 64, -128, 128]
    /// Page 3: tiny jumps for lining a track up with the other one by ear.
    static let jumpBeatsPage3: [Double] = [-1.0 / 32, 1.0 / 32, -1.0 / 16, 1.0 / 16, -1.0 / 8, 1.0 / 8, -1.0 / 4, 1.0 / 4]
    /// Beat jump pads page: 0 = 1-8 beats, 1 = 16-128 beats. Pressing BEAT JUMP again flips it.
    var jumpPage: Int = UserDefaults.standard.integer(forKey: "jumpPage") {
        didSet { UserDefaults.standard.set(jumpPage, forKey: "jumpPage") }
    }
    var jumpSizes: [Double] { jumpPage == 2 ? DeckModel.jumpBeatsPage3 : jumpPage == 1 ? DeckModel.jumpBeatsPage2 : DeckModel.jumpBeats }
    func flipJumpPage() { jumpPage = (jumpPage + 1) % 3 }
    static let loopBeats: [Double] = [0.25, 0.5, 1, 2, 4, 8, 16, 32]
    static func beatsText(_ b: Double) -> String { b < 1 && b > 0 ? "1/\(Int((1 / b).rounded()))" : "\(Int(b))" }

    func padDown(_ i: Int, shifted: Bool = false) {
        litPad = i
        switch padMode {
        case .hotCue: shifted ? clearHotCue(i) : hotCueDown(i)
        case .beatJump: if !shifted { beatJump(jumpSizes[i]) }
        case .beatLoop: if !shifted { beatLoop(DeckModel.loopBeats[i]) }
        case .sampler:
            if playsNotes {
                // SHIFT + pad 1 / 2: octave down / up
                if shifted { if i == 0 { shiftOctave(-1) } else if i == 1 { shiftOctave(1) } }
                else { notes?.noteOn(i) }
            } else {
                shifted ? sampler?.stop(i) : sampler?.trigger(i)
            }
        }
    }
    /// Left decks (1, 3) play the note synth in SAMPLER mode, right decks (2, 4) the 909 kit.
    var playsNotes: Bool { index % 2 == 0 }
    @ObservationIgnored var notes: NoteSynth?
    /// Octave of the note pads (−2…+2), shown on screen.
    var noteOctave = 0
    func shiftOctave(_ d: Int) {
        notes?.shiftOctave(d)
        noteOctave = notes?.octave.pointee ?? 0
    }
    /// The 909 kit the SAMPLER pads play (shared by every deck).
    @ObservationIgnored var sampler: Sampler?

    func padUp(_ i: Int) {
        if litPad == i { litPad = nil }
        if padMode == .hotCue { hotCueUp(i) }
        if padMode == .sampler && playsNotes { notes?.noteOff(i) }
    }

    @ObservationIgnored private var previewing = false
    @ObservationIgnored private var hotPreview: Int?
    @ObservationIgnored private var loadToken = 0

    init(index: Int, dsp: DeckDSP) {
        self.index = index
        self.dsp = dsp
        // The DDJ keeps its pad mode but cannot report it; start from the last one seen.
        if let raw = UserDefaults.standard.string(forKey: "padMode\(index)"), let m = PadMode(rawValue: raw) { padMode = m }
    }

    var p: UnsafeMutablePointer<DeckParams> { dsp.params }
    var range: Double { DeckModel.ranges[rangeIndex] }
    var hasTrack: Bool { track != nil && !loading }

    /// Current playhead in seconds (read straight from the audio thread, not observed).
    var position: Double { p.pointee.position / srcRate }
    var beatLength: Double? { bpm.map { 60 / $0 } }
    var currentBPM: Double? { bpm.map { $0 * (1 + pitch) } }
    var atCue: Bool { abs(position - cuePoint) < 0.02 }

    /// Mouse held on the big waveform of a playing track: the record stops like a hand on vinyl.
    func holdPlatter(_ on: Bool) { p.pointee.mouseHold = on }
    /// While held: move the record by this many seconds (scratching with the mouse).
    func movePlatter(_ seconds: Double) { p.pointee.mouseScrub += seconds * srcRate }
    var platterHeld: Bool { p.pointee.mouseHold }

    func seek(_ seconds: Double) {
        guard hasTrack else { return }
        let s = min(max(0, seconds), max(0, duration - 0.001))
        p.pointee.seekTarget = s * srcRate
        p.pointee.seekSeq += 1
        p.pointee.position = s * srcRate
    }

    // MARK: loading

    func load(_ incoming: Track) {
        let t = enrich?(incoming) ?? incoming
        if playing {
            message = "Deck \(index + 1) is playing — pause it first"
            return
        }
        loadToken += 1
        let token = loadToken
        loading = true
        message = nil
        track = t
        waveform = nil
        syncOn = false
        let needsTempo = t.bpm == nil || t.firstBeat == nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try TrackLoader.load(t.url, analyseTempo: needsTempo, anlz: t.anlz) }
            DispatchQueue.main.async {
                guard let self, token == self.loadToken else { return }
                self.finishLoad(t, result)
            }
        }
    }

    private func finishLoad(_ t: Track, _ result: Result<LoadedTrack, Error>) {
        loading = false
        switch result {
        case .failure(let e):
            track = nil
            message = "Could not load \(t.url.lastPathComponent): \(e.localizedDescription)"
            dsp.swap(nil, startAt: 0)
        case .success(let lt):
            srcRate = lt.buffer.sampleRate
            duration = Double(lt.buffer.frames) / srcRate
            waveform = lt.waveform
            bpm = t.bpm ?? lt.detectedBPM
            firstBeat = t.firstBeat ?? lt.detectedFirstBeat ?? 0
            if var tr = track {
                tr.duration = duration
                if tr.bpm == nil { tr.bpm = bpm }
                track = tr
            }
            hotCues = (0..<8).map { t.hotCues[$0] }
            playedSeconds = 0
            reportedPlayed = false
            loopIn = nil; loopOut = nil; loopActive = false
            cuePoint = t.memoryCue ?? (t.firstBeat != nil ? max(0, firstBeat) : lt.firstSound)
            dsp.swap(lt.buffer, startAt: cuePoint * srcRate)
        }
    }

    func eject() {
        guard !playing else { return }
        track = nil; waveform = nil; bpm = nil; duration = 0
        dsp.swap(nil, startAt: 0)
    }

    // MARK: transport

    func playPause() {
        guard hasTrack else { return }
        previewing = false
        hotPreview = nil
        if playing {
            playing = false
        } else {
            if syncOn { alignPhase() }
            playing = true
        }
    }

    /// CDJ-style CUE: while playing, go back to the cue and stop. While paused at the cue, play
    /// as long as it is held. While paused elsewhere, set the cue there (and preview it).
    func cueDown() {
        guard hasTrack else { return }
        if playing && !previewing {
            playing = false
            seek(cuePoint)
            return
        }
        if !atCue { cuePoint = quantized(position) ; seek(cuePoint) }
        previewing = true
        playing = true
    }

    func cueUp() {
        guard previewing else { return }
        previewing = false
        playing = false
        seek(cuePoint)
    }

    func jumpToStart() { seek(0) ; if !playing { cuePoint = 0 } }

    func hotCueDown(_ i: Int) {
        guard hasTrack else { return }
        if let h = hotCues[i] {
            seek(h)
            if !playing { playing = true; hotPreview = i }
        } else {
            hotCues[i] = quantized(position)
        }
    }

    func hotCueUp(_ i: Int) {
        guard hotPreview == i, let h = hotCues[i] else { return }
        hotPreview = nil
        playing = false
        seek(h)
    }

    func clearHotCue(_ i: Int) { hotCues[i] = nil }

    // MARK: tempo

    func setPitchFader(_ v: Double) {
        pitchFader = min(max(v, -1), 1)
        if !syncOn || leader == nil { pitch = pitchFader * range }
    }

    func cycleRange() {
        rangeIndex = (rangeIndex + 1) % DeckModel.ranges.count
        if !syncOn || leader == nil { pitch = pitchFader * range }
    }

    func resetPitch() { setPitchFader(0) }

    /// SYNC: lock this deck's tempo (and beat phase) to the tempo master.
    /// Pressed on the master itself it only turns SYNC on; the master keeps its own tempo.
    func syncPressed() {
        if syncOn { syncOn = false; return }
        guard hasTrack, bpm != nil else { message = "Sync needs a track with a BPM"; return }
        if masterDeck?() == nil, let o = other, o.hasTrack, o.bpm != nil { makeMaster?(o.index) }
        syncOn = true
        matchTempo()
        if leader?.playing == true { alignPhase() }
    }

    /// The deck this one follows when synced (the master, unless this deck is the master).
    var leader: DeckModel? {
        guard let m = masterDeck?(), m !== self, m.hasTrack, m.bpm != nil else { return nil }
        return m
    }

    /// Follows the master's tempo (called every tick while SYNC is on).
    func matchTempo() {
        guard let m = leader, let mb = m.currentBPM, let b = bpm, b > 0 else { return }
        var ratio = mb / b
        if ratio > 1.5 { ratio /= 2 } else if ratio < 0.75 { ratio *= 2 }
        let newPitch = ratio - 1
        if abs(newPitch - pitch) > 1e-6 { pitch = newPitch }
    }

    func beatPhase(_ t: Double) -> Double? {
        guard let bl = beatLength else { return nil }
        let x = (t - firstBeat) / bl
        return x - floor(x)
    }

    func alignPhase() {
        guard let o = leader, o.playing, let pb = o.beatPhase(o.position), let pa = beatPhase(position), let bl = beatLength else { return }
        var d = pb - pa
        d -= d.rounded()
        seek(position + d * bl)
    }

    func quantized(_ t: Double) -> Double {
        guard quantize, let bl = beatLength else { return t }
        return firstBeat + ((t - firstBeat) / bl).rounded() * bl
    }

    // MARK: loops / jumps

    private func pushLoop() {
        p.pointee.loopStart = (loopIn ?? 0) * srcRate
        p.pointee.loopEnd = (loopOut ?? 0) * srcRate
        p.pointee.loopActive = loopActive && loopIn != nil && loopOut != nil
    }

    func setLoopIn() {
        guard hasTrack else { return }
        loopIn = quantized(position)
        loopOut = nil
        loopActive = false
    }

    func setLoopOut() {
        guard hasTrack, let li = loopIn else { return }
        var out = quantized(position)
        if out <= li + 0.01 { out = position }
        guard out > li + 0.01 else { return }
        loopOut = out
        loopActive = true
        if position >= out { seek(li) }
    }

    func reloopExit() {
        guard hasTrack else { return }
        if loopActive { loopActive = false; return }
        guard let li = loopIn, loopOut != nil else { return }
        loopActive = true
        seek(li)
    }

    func beatLoop(_ beats: Double) {
        guard hasTrack else { return }
        let bl = beatLength ?? 0.5
        let len = beats * bl
        if loopActive, let a = loopIn, let b = loopOut, abs((b - a) - len) < 0.001 {
            loopActive = false
            return
        }
        var start = position
        if quantize, beatLength != nil {
            // The beat we are on, or the next one when it is less than a quarter beat away: a deck
            // parked on a beat (a cue at the first downbeat after silence) sits a few ms early and
            // must not loop the empty beat before it.
            let k = floor((position - firstBeat) / bl + 0.25)
            start = firstBeat + k * bl
            if beats < 1 {   // snap short loops to the sub-beat grid
                let sub = max(0, floor((position - start) / len))
                start += sub * len
            }
        }
        loopIn = start
        loopOut = start + len
        loopActive = true
        if position >= start + len {
            seek(start + (position - start).truncatingRemainder(dividingBy: len))
        } else if position < start && !playing {
            seek(start)
        }
    }

    func resizeLoop(_ factor: Double) {
        guard loopActive, let a = loopIn, let b = loopOut else { return }
        let len = (b - a) * factor
        guard len > 0.01 else { return }
        loopOut = a + len
        pushLoop()
        if position >= a + len { seek(a + (position - a).truncatingRemainder(dividingBy: len)) }
    }

    func beatJump(_ beats: Double) {
        guard hasTrack else { return }
        let bl = beatLength ?? 0.5
        seek(position + beats * bl)
    }

    /// Called ~30 times a second.
    func tick() {
        if syncOn { matchTempo() }
        if playing && !previewing && fader > 0.05, !reportedPlayed, let t = track {
            playedSeconds += 1.0 / 30
            if playedSeconds >= 30 { reportedPlayed = true; onPlayed?(t, index) }
        }
        if playing && !previewing && hasTrack && position >= duration - 0.01 {
            playing = false
        }
    }
}

@Observable final class MixerModel {
    @ObservationIgnored let m: UnsafeMutablePointer<MasterParams>
    var master = 0.8 { didSet { m.pointee.master = master } }
    var cueMix = 0.0 { didSet { m.pointee.cueMix = cueMix } }
    var headphones = 0.7 { didSet { m.pointee.headphones = headphones } }

    /// Xone-style filter on the DDJ's BEAT FX section: LEVEL/DEPTH is FREQ, the 1 / 2 / MASTER switch
    /// picks where it goes, BEAT FX ON/OFF turns it on. RESO and the mode are set in the app.
    enum FilterMode: Int, CaseIterable { case lpf, bpf, hpf
        var name: String { ["LPF", "BPF", "HPF"][rawValue] }
    }
    enum FilterTarget: Int, CaseIterable { case ch1, ch2, master
        var name: String { ["1", "2", "MASTER"][rawValue] }
    }
    /// On from the start (the knob works straight away; fully open it changes nothing); remembered.
    var filterOn = UserDefaults.standard.object(forKey: "filterOn") as? Bool ?? true {
        didSet { m.pointee.fxOn = filterOn; UserDefaults.standard.set(filterOn, forKey: "filterOn") }
    }
    var filterFreq = 1.0 { didSet { m.pointee.fxFreq = filterFreq } }
    var filterReso = UserDefaults.standard.object(forKey: "filterReso") as? Double ?? 0.3 {
        didSet { m.pointee.fxReso = filterReso; UserDefaults.standard.set(filterReso, forKey: "filterReso") }
    }
    var filterMode = FilterMode(rawValue: UserDefaults.standard.integer(forKey: "filterMode")) ?? .lpf {
        didSet { m.pointee.fxMode = filterMode.rawValue; UserDefaults.standard.set(filterMode.rawValue, forKey: "filterMode") }
    }
    var filterTarget = FilterTarget(rawValue: UserDefaults.standard.object(forKey: "filterTarget") as? Int ?? 2) ?? .master {
        didSet { m.pointee.fxTarget = filterTarget.rawValue; UserDefaults.standard.set(filterTarget.rawValue, forKey: "filterTarget") }
    }
    /// Send reverb (REVERB panel): SEND is the DDJ's HEADPHONES MIX (CUE/MASTER) knob; the rest is set in the app and remembered.
    enum VerbType: Int, CaseIterable { case plate, room, spring
        var name: String { ["PLATE", "ROOM", "SPRING"][rawValue] }
    }
    enum VerbMod: Int, CaseIterable { case off, light, deep
        var name: String { ["OFF", "LIGHT", "DEEP"][rawValue] }
    }
    private static func saved(_ k: String, _ d: Double) -> Double { UserDefaults.standard.object(forKey: k) as? Double ?? d }
    var reverbSend = 0.0 { didSet { m.pointee.reverb.send = reverbSend } }
    var reverbMix = saved("verbMix", 0.5) { didSet { m.pointee.reverb.mix = reverbMix; UserDefaults.standard.set(reverbMix, forKey: "verbMix") } }
    var reverbDecay = saved("verbDecay", 0.5) { didSet { m.pointee.reverb.decay = reverbDecay; UserDefaults.standard.set(reverbDecay, forKey: "verbDecay") } }
    var reverbPredelay = saved("verbPredelay", 0.15) { didSet { m.pointee.reverb.predelay = reverbPredelay; UserDefaults.standard.set(reverbPredelay, forKey: "verbPredelay") } }
    var reverbLow = saved("verbLow", 0.5) { didSet { m.pointee.reverb.low = reverbLow; UserDefaults.standard.set(reverbLow, forKey: "verbLow") } }
    var reverbHigh = saved("verbHigh", 0.5) { didSet { m.pointee.reverb.high = reverbHigh; UserDefaults.standard.set(reverbHigh, forKey: "verbHigh") } }
    var reverbShimmer = saved("verbShimmer", 0) { didSet { m.pointee.reverb.shimmer = reverbShimmer; UserDefaults.standard.set(reverbShimmer, forKey: "verbShimmer") } }
    var reverbType = VerbType(rawValue: UserDefaults.standard.integer(forKey: "verbType")) ?? .plate {
        didSet { m.pointee.reverb.type = reverbType.rawValue; UserDefaults.standard.set(reverbType.rawValue, forKey: "verbType") }
    }
    var reverbMod = VerbMod(rawValue: UserDefaults.standard.object(forKey: "verbMod") as? Int ?? 1) ?? .light {
        didSet { m.pointee.reverb.mod = reverbMod.rawValue; UserDefaults.standard.set(reverbMod.rawValue, forKey: "verbMod") }
    }

    /// Cutoff in Hz for the FREQ readout (same curve as the audio side).
    var filterHz: Double { 20 * pow(1000, filterFreq) }

    init(_ m: UnsafeMutablePointer<MasterParams>) {
        self.m = m
        m.pointee.cueMix = cueMix
        m.pointee.fxOn = filterOn; m.pointee.fxFreq = filterFreq; m.pointee.fxReso = filterReso
        m.pointee.fxMode = filterMode.rawValue; m.pointee.fxTarget = filterTarget.rawValue
        m.pointee.reverb = ReverbParams(send: reverbSend, mix: reverbMix, decay: reverbDecay, predelay: reverbPredelay,
                                        low: reverbLow, high: reverbHigh, shimmer: reverbShimmer,
                                        type: reverbType.rawValue, mod: reverbMod.rawValue)
    }
}

@Observable final class AppModel {
    @ObservationIgnored let engine = MixEngine()
    @ObservationIgnored let output: AudioOutput
    @ObservationIgnored let midi = MIDIManager()
    /// All four decks; `decks` are the ones in use (2 or 4, Settings in the top bar).
    let allDecks: [DeckModel]
    var decks: [DeckModel] { Array(allDecks.prefix(deckCount)) }
    var deckCount: Int = UserDefaults.standard.integer(forKey: "deckCount") == 4 ? 4 : 2 {
        didSet {
            UserDefaults.standard.set(deckCount, forKey: "deckCount")
            if deckCount == 2 {
                for d in allDecks.dropFirst(2) { d.playing = false; d.pfl = false }
                side = [0, 1]
            }
        }
    }
    /// Which deck each side of the controller plays: left 0 or 2 (deck 1 / 3), right 1 or 3 (deck 2 / 4).
    var side: [Int] = [0, 1] { didSet { sidesChanged() } }
    func switchSide(_ s: Int) { if deckCount == 4 { side[s] = side[s] == s ? s + 2 : s } }
    private func sideDeck(_ ch: UInt8) -> DeckModel { allDecks[side[Int(ch)]] }
    private func sidesChanged() {
        engine.master.pointee.sideL = side[0]
        engine.master.pointee.sideR = side[1]
        for d in allDecks { d.other = allDecks[side[d.index % 2 == 0 ? 1 : 0]] }
        ledCache.removeAll()
        if controllerName != nil { side.forEach { sendPadMode(allDecks[$0]) } }
    }
    let mixer: MixerModel
    let library = Library()

    var controllerName: String?
    var audioDevices: [AudioDevice] = []
    var outputDevice: AudioDevice?
    var audioError: String?
    var lastMIDI = ""
    var shift = false
    /// Tempo master deck (rekordbox-style): the first deck to play, passed on when it stops,
    /// or set with a long press on BEAT SYNC / the MASTER tag.
    var masterIndex: Int? { didSet { for d in allDecks { d.isMaster = d.index == masterIndex } } }
    /// MIDI CC that drives the MASTER knob, as (status << 8 | cc). Learnable; default guess is channel 7 CC 0x08.
    var jogScale: Double = UserDefaults.standard.object(forKey: "jogScale") as? Double ?? 0.5 {
        didSet {
            UserDefaults.standard.set(jogScale, forKey: "jogScale")
            for d in engine.decks { d.params.pointee.jogScale = jogScale }
        }
    }
    var accent: Accent = Accent.current {
        didSet { Accent.current = accent; UserDefaults.standard.set(accent.rawValue, forKey: "accent") }
    }
    /// Seconds of music across the scrolling waveforms (top bar zoom menu).
    var zoomSeconds: Double = (UserDefaults.standard.object(forKey: "zoomSeconds") as? Double) ?? 12 {
        didSet { UserDefaults.standard.set(zoomSeconds, forKey: "zoomSeconds") }
    }
    var glow: Bool = V.glow {
        didSet { V.glow = glow; UserDefaults.standard.set(glow, forKey: "glow") }
    }
    var waveStyle: WaveStyle = WaveStyle(rawValue: UserDefaults.standard.string(forKey: "waveStyle") ?? "") ?? .threeBand {
        didSet { UserDefaults.standard.set(waveStyle.rawValue, forKey: "waveStyle") }
    }
    /// Waveform colour from the palette menu (3-Band, Blue, Red).
    var waveColor: WaveColor = WaveColor.current {
        didSet { WaveColor.current = waveColor; UserDefaults.standard.set(waveColor.rawValue, forKey: "waveColor") }
    }
    /// DDJ-400 MASTER LEVEL knob (channel 7, CC 0x08 / 0x28).
    @ObservationIgnored private let masterCC = 0xB608

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var clickMonitor: Any?
    @ObservationIgnored private var keyMonitor: Any?
    /// Waveform zoom steps (seconds across), shared by the top bar menu and the − / + keys.
    static let zoomSteps: [Double] = [4, 6, 8, 12, 16, 24]
    @ObservationIgnored private var msb: [UInt16: UInt8] = [:]   // 14-bit CC high bytes, MIDI thread only
    @ObservationIgnored private var ledCache: [UInt16: UInt8] = [:]
    @ObservationIgnored private var userPickedDevice = false
    @ObservationIgnored private var blink = 0

    init() {
        output = AudioOutput(engine: engine)
        let dsps = engine.decks
        allDecks = (0..<4).map { DeckModel(index: $0, dsp: dsps[$0]) }
        mixer = MixerModel(engine.master)
        allDecks[0].other = allDecks[1]; allDecks[1].other = allDecks[0]
        allDecks[2].other = allDecks[1]; allDecks[3].other = allDecks[0]
        for d in engine.decks { d.params.pointee.jogScale = jogScale }
        for d in allDecks {
            d.enrich = { [weak self] t in self?.library.withRekordboxData(t) ?? t }
            d.onPlayed = { [weak self] t, deck in self?.library.markPlayed(t, deck: deck) }
            d.masterDeck = { [weak self] in self?.masterIndex.map { self!.allDecks[$0] } }
            d.makeMaster = { [weak self] i in self?.setMaster(i) }
            d.onPadModeSelected = { [weak self] d in self?.sendPadMode(d) }
            d.sampler = engine.sampler
            d.notes = engine.notes
        }

        midi.onMessage = { [weak self] s, d1, d2 in self?.midiIn(s, d1, d2) }
        midi.onConnectionChange = { [weak self] name in
            guard let self else { return }
            self.controllerName = name
            self.ledCache.removeAll()
            if name != nil {
                self.pickAudioDevice()
                // The DDJ can't report its pad mode, but it takes one: put it in the app's mode.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.side.forEach { self.sendPadMode(self.allDecks[$0]) } }
            }
        }
        // snapshots (--snapshot) never touch the DDJ or the audio device: the real app may be playing
        if !snapshotMode { midi.connect() }
        controllerName = snapshotMode ? nil : midi.deviceName
        if controllerName != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                self.side.forEach { self.sendPadMode(self.allDecks[$0]) }
            }
        }
        if !snapshotMode {
            pickAudioDevice()
            watchAudioDevices()
        }
        library.restore()
        // Clicking anywhere outside a text field ends editing (e.g. the browser search box).
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { e in
            if let w = e.window, let editor = w.firstResponder as? NSTextView, editor.isFieldEditor,
               let field = editor.delegate as? NSView,
               let hit = w.contentView?.superview?.hitTest(e.locationInWindow) ?? w.contentView?.hitTest(e.locationInWindow),
               !hit.isDescendant(of: field) {
                w.makeFirstResponder(nil)
            }
            return e
        }
        // − and + zoom the scrolling waveforms out and in (not while typing in a text field)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  !((e.window?.firstResponder as? NSTextView)?.isFieldEditor ?? false),
                  let ch = e.charactersIgnoringModifiers else { return e }
            let steps = AppModel.zoomSteps
            let i = steps.firstIndex { $0 >= self.zoomSeconds } ?? steps.count - 1
            switch ch {
            case "+", "=": self.zoomSeconds = steps[max(0, i - 1)]; return nil
            case "-", "_": self.zoomSeconds = steps[min(steps.count - 1, steps[i] > self.zoomSeconds ? i : i + 1)]; return nil
            default: return e
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        if ProcessInfo.processInfo.environment["DECKMIX_PULSE"] != nil {   // perf check: EQ knob moving at 60 Hz
            var ph = 0.0
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in ph += 0.05; self?.decks[0].eqHigh = 0.5 + 0.3 * sin(ph) }
            RunLoop.main.add(t, forMode: .common)
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: audio devices

    func pickAudioDevice() {
        audioDevices = AudioDevices.all()
        if userPickedDevice, let cur = outputDevice, audioDevices.contains(where: { $0.id == cur.id }) { return }
        let ddj = audioDevices.first { d in MIDIManager.match.contains { d.name.localizedCaseInsensitiveContains($0) } }
        let def = audioDevices.first { $0.id == AudioDevices.defaultOutput() } ?? audioDevices.first
        if let d = ddj ?? def, d.id != outputDevice?.id { startAudio(d) }
    }

    func chooseOutput(_ d: AudioDevice) {
        userPickedDevice = true
        startAudio(d)
    }

    private func startAudio(_ d: AudioDevice) {
        do {
            try output.start(d)
            outputDevice = d
            audioError = nil
        } catch {
            audioError = error.localizedDescription
            outputDevice = nil
        }
    }

    private func watchAudioDevices() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            guard let self else { return }
            let before = self.outputDevice?.id
            self.audioDevices = AudioDevices.all()
            if let b = before, !self.audioDevices.contains(where: { $0.id == b }) {
                self.outputDevice = nil
                self.userPickedDevice = false
            }
            self.pickAudioDevice()
        }
    }

    // MARK: loading

    func loadSelected(to deck: Int) {
        guard let t = library.selectedTrack else { return }
        allDecks[deck].load(t)
    }

    /// Double-click: the first deck that is not playing.
    func loadToFreeDeck(_ t: Track) {
        if let d = decks.first(where: { !$0.playing && $0.track == nil }) ?? decks.first(where: { !$0.playing }) {
            d.load(t)
        }
    }

    func load(url: URL, to deck: Int) {
        let t = library.track(for: url) ?? Track(url: url, title: url.deletingPathExtension().lastPathComponent)
        allDecks[deck].load(t)
    }

    // MARK: MIDI in (CoreMIDI thread)

    private func midiIn(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        let type = status & 0xF0
        let ch = status & 0x0F
        let text = String(format: "%02X %02X %02X", status, d1, d2)

        // Time-critical: jog wheels go straight to the audio parameters.
        let sideIndex = ch == 0 ? engine.master.pointee.sideL : engine.master.pointee.sideR
        if type == 0xB0 && ch <= 1 {
            let p = engine.decks[sideIndex].params
            let delta = Int(d2) - 64
            switch d1 {
            case DDJ400.jogRing, DDJ400.jogPlatter: p.pointee.bendTotal += delta; return
            case DDJ400.jogPlatterVinyl: p.pointee.jogTotal += delta; return
            case DDJ400.jogShift: p.pointee.searchTotal += delta; return
            default: break
            }
        }
        if (type == 0x90 || type == 0x80) && ch <= 1 && (d1 == DDJ400.jogTouch || d1 == DDJ400.jogTouchShift) {
            // SHIFT + touch is search, not scratch: the platter must not hold the record
            engine.decks[sideIndex].params.pointee.jogTouched = d1 == DDJ400.jogTouch && type == 0x90 && d2 > 0
            return
        }

        if type == 0xB0 {
            if ch == 6 && d1 == DDJ400.browse {
                let delta = d2 < 64 ? Int(d2) : Int(d2) - 128
                DispatchQueue.main.async { self.library.browse(delta); self.lastMIDI = text }
                return
            }
            var cc = d1
            var value: Int
            let key = UInt16(status) << 8
            if d1 < 0x20 {
                msb[key | UInt16(d1)] = d2
                value = Int(d2) << 7
            } else if d1 < 0x40 {
                cc = d1 - 0x20
                value = Int(msb[key | UInt16(cc)] ?? 0) << 7 | Int(d2)
            } else {
                value = Int(d2) << 7
            }
            let v = Double(value) / 16383
            DispatchQueue.main.async { self.control(ch: ch, cc: cc, v: v, raw: value); self.lastMIDI = text }
        } else if type == 0x90 || type == 0x80 {
            let on = type == 0x90 && d2 > 0
            DispatchQueue.main.async { self.button(ch: ch, note: d1, on: on); self.lastMIDI = text }
        }
    }

    /// Knob with a centre detent: snap near the middle to exactly flat.
    private func detent(_ v: Double) -> Double { abs(v - 0.5) < 0.012 ? 0.5 : v }

    private func control(ch: UInt8, cc: UInt8, v: Double, raw: Int) {
        let key = Int(0xB0 | ch) << 8 | Int(cc)
        if key == masterCC { mixer.master = v; return }
        if ch <= 1 {
            let d = sideDeck(ch)
            switch cc {
            case DDJ400.tempo: d.setPitchFader((Double(raw) - 8192) / 8192)
            case DDJ400.trim: d.trim = detent(v)
            case DDJ400.knobHigh: d.eqHigh = detent(v)      // HIGH → HIGH
            case DDJ400.knobMid: d.eqHiMid = detent(v)      // MID  → HI MID
            case DDJ400.knobLow: d.eqLoMid = detent(v)      // LOW  → LO MID
            case DDJ400.channelFader: d.fader = v
            default: break
            }
        } else if ch == 4 {
            if cc == DDJ400.beatFxLevel { mixer.filterFreq = v }
        } else if ch == 6 {
            switch cc {
            case DDJ400.filterCh1: sideDeck(0).eqLow = detent(v)   // FILTER → LOW
            case DDJ400.filterCh2: sideDeck(1).eqLow = detent(v)
            case DDJ400.headphoneMix: mixer.reverbSend = v        // HEADPHONES MIX (CUE/MASTER) → reverb send; cue mix is set in the app
            default: break
            }
        }
    }

    private func button(ch: UInt8, note: UInt8, on: Bool) {
        if ch <= 1 {
            let d = sideDeck(ch)
            switch note {
            case DDJ400.play: if on { d.playPause() }
            case DDJ400.cue: on ? d.cueDown() : d.cueUp()
            case DDJ400.shiftCue: if on { d.jumpToStart() }
            case DDJ400.loopIn: if on { d.setLoopIn() }
            case DDJ400.loopOut: if on { d.setLoopOut() }
            case DDJ400.reloopExit: if on { d.reloopExit() }
            case DDJ400.reloopStop: if on { d.reloopExit(); d.playing = false }
            case DDJ400.callLeft: if on { d.loopActive ? d.resizeLoop(0.5) : d.beatJump(-4) }
            case DDJ400.callRight: if on { d.loopActive ? d.resizeLoop(2) : d.beatJump(4) }
            case DDJ400.quickJumpBack: if on { d.beatJump(-16) }
            case DDJ400.quickJumpFwd: if on { d.beatJump(16) }
            case DDJ400.headphoneCue: if on { d.pfl.toggle() }
            case DDJ400.sync: if on { d.syncPressed() }
            case DDJ400.syncLong: if on { setMaster(d.index) }
            case DDJ400.modeHotCue: if on { d.setModeFromDevice(.hotCue) }
            case DDJ400.modeBeatLoop: if on { d.setModeFromDevice(.beatLoop) }
            case DDJ400.modeBeatJump: if on { d.padMode == .beatJump ? d.flipJumpPage() : d.setModeFromDevice(.beatJump) }
            case DDJ400.modeSampler: if on { d.setModeFromDevice(.sampler) }
            case DDJ400.shiftSync: if on { d.cycleRange() }
            case DDJ400.quantize: if on { d.quantize.toggle() }
            case DDJ400.shift: shift = on
            default: break
            }
        } else if ch == 4 {
            guard on else { return }
            switch note {
            case DDJ400.beatFxCh1: mixer.filterTarget = .ch1
            case DDJ400.beatFxCh2: mixer.filterTarget = .ch2
            case DDJ400.beatFxMaster: mixer.filterTarget = .master
            case DDJ400.beatFxOn: mixer.filterOn.toggle()
            case DDJ400.beatFxShiftOn: mixer.filterOn = false
            case DDJ400.beatLeft: mixer.filterMode = MixerModel.FilterMode(rawValue: max(0, mixer.filterMode.rawValue - 1))!
            case DDJ400.beatRight: mixer.filterMode = MixerModel.FilterMode(rawValue: min(2, mixer.filterMode.rawValue + 1))!
            default: break
            }
        } else if ch == 6 {
            switch note {
            case DDJ400.loadDeck1: if on { loadSelected(to: side[0]) }
            case DDJ400.loadDeck2: if on { loadSelected(to: side[1]) }
            case DDJ400.browsePress: if on { library.browsePress() }
            case DDJ400.browseShift: if on { library.browseBack() }
            default: break
            }
        } else if ch >= DDJ400.padsDeck1 && ch <= DDJ400.padsDeck2Shift {
            let deck = ch < DDJ400.padsDeck2 ? 0 : 1
            let shifted = ch == DDJ400.padsDeck1Shift || ch == DDJ400.padsDeck2Shift
            let d = allDecks[side[deck]]
            let pad = Int(note & 0x0F)
            let mode: DeckModel.PadMode?
            switch note & 0xF0 {
            case 0x00: mode = .hotCue
            case 0x20: mode = .beatJump
            case 0x30: mode = .sampler
            case 0x60: mode = .beatLoop
            default: mode = nil
            }
            if let mode, pad < 8 {
                d.setModeFromDevice(mode)
                on ? d.padDown(pad, shifted: shifted) : d.padUp(pad)
            }
        }
    }

    /// Switches the DDJ's pads to this deck's mode (the same note its mode button sends).
    func sendPadMode(_ d: DeckModel) {
        let note: UInt8
        switch d.padMode {
        case .hotCue: note = DDJ400.modeHotCue
        case .beatLoop: note = DDJ400.modeBeatLoop
        case .beatJump: note = DDJ400.modeBeatJump
        case .sampler: note = DDJ400.modeSampler
        }
        guard let s = side.firstIndex(of: d.index) else { return }   // not on the controller now
        midi.send(0x90 | UInt8(s), note, 0x7F)
    }

    func setMaster(_ i: Int) {
        guard allDecks[i].hasTrack else { return }
        masterIndex = i
    }

    /// Keeps a sensible master: a deck that stops or loses its track hands over to a playing deck.
    private func updateMaster() {
        let playing = decks.filter { $0.playing && $0.hasTrack }
        if let m = masterIndex {
            let md = allDecks[m]
            if !md.hasTrack {
                masterIndex = playing.first?.index ?? decks.first { $0.hasTrack }?.index
            } else if !md.playing, let p = playing.first(where: { $0.index != m }) {
                masterIndex = p.index
            }
        } else if let p = playing.first {
            masterIndex = p.index
        }
    }

    // MARK: tick + LEDs

    private func tick() {
        updateMaster()
        decks.forEach { $0.tick() }
        keepAwake(decks.contains { $0.playing })
        guard controllerName != nil else { return }
        blink += 1
        let blinkOn = (blink / 8) % 2 == 0
        led(0x94, DDJ400.beatFxOn, mixer.filterOn)
        led(0x94, DDJ400.beatFxShiftOn, mixer.filterOn)
        for (s, i) in side.enumerated() {
            let d = allDecks[i]
            let ch = UInt8(s)
            led(0x90 | ch, DDJ400.vinylMode, true)
            led(0x90 | ch, DDJ400.play, d.playing || (d.hasTrack && !d.playing && blinkOn))
            led(0x90 | ch, DDJ400.cue, d.hasTrack && (d.atCue || (!d.playing && blinkOn)))
            led(0x90 | ch, DDJ400.headphoneCue, d.pfl)
            led(0x90 | ch, DDJ400.sync, d.syncOn)
            led(0x90 | ch, DDJ400.loopIn, d.loopActive)
            led(0x90 | ch, DDJ400.loopOut, d.loopActive)
            led(0x90 | ch, DDJ400.reloopExit, d.loopIn != nil && d.loopOut != nil)
            let padCh = 0x90 | (s == 0 ? DDJ400.padsDeck1 : DDJ400.padsDeck2)
            for i in 0..<8 { led(padCh, UInt8(i), d.hotCues[i] != nil) }
            for i in 0..<8 { led(padCh, 0x30 + UInt8(i), true) }     // sampler: every slot has a sound
            let loopLen = d.loopActive ? (d.loopOut ?? 0) - (d.loopIn ?? 0) : 0
            for i in 0..<8 {
                let on = loopLen > 0 && abs(loopLen - DeckModel.loopBeats[i] * (d.beatLength ?? 0.5)) < 0.002
                led(padCh, 0x60 + UInt8(i), on)
            }
            let lvl = max(d.p.pointee.meterL, d.p.pointee.meterR)
            let db = 20 * log10(max(lvl, 1e-5))
            let vu = UInt8(max(0, min(127, (Double(db) + 42) / 42 * 127)))
            send(0xB0 | ch, DDJ400.vuMeter, vu)
        }
    }

    /// While any deck plays, the display (and Mac) must not go to sleep.
    @ObservationIgnored private var awakeID: IOPMAssertionID = 0
    private func keepAwake(_ on: Bool) {
        if on && awakeID == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "DeckMix is playing" as CFString, &awakeID)
        } else if !on && awakeID != 0 {
            IOPMAssertionRelease(awakeID)
            awakeID = 0
        }
    }

    private func led(_ status: UInt8, _ note: UInt8, _ on: Bool) { send(status, note, on ? 0x7F : 0x00) }

    private func send(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        let key = UInt16(status) << 8 | UInt16(d1)
        if ledCache[key] == d2 { return }
        ledCache[key] = d2
        midi.send(status, d1, d2)
    }
}
