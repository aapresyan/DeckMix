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
    /// The second controller's headphones.
    var cueMix2 = 0.0 { didSet { m.pointee.cueMix2 = cueMix2 } }
    var headphones2 = 0.7 { didSet { m.pointee.headphones2 = headphones2 } }

    enum FilterMode: Int, CaseIterable { case lpf, bpf, hpf
        var name: String { ["LPF", "BPF", "HPF"][rawValue] }
    }
    enum FilterTarget: Int, CaseIterable { case ch1, ch2, master
        var name: String { ["1", "2", "MASTER"][rawValue] }
    }
    /// The send effect (REVERB panel); its settings are in FxModel, one set per controller.
    enum VerbType: Int, CaseIterable { case plate, room, spring, hall, echo, pingPong, dub, flanger, phaser
        var name: String { ["PLATE", "ROOM", "SPRING", "HALL", "ECHO", "PING PONG", "DUB", "FLANGER", "PHASER"][rawValue] }
        var isReverb: Bool { rawValue <= 3 }
        var isEcho: Bool { (4...6).contains(rawValue) }
    }
    enum VerbMod: Int, CaseIterable { case off, light, deep
        var name: String { ["OFF", "LIGHT", "DEEP"][rawValue] }
    }
    init(_ m: UnsafeMutablePointer<MasterParams>) {
        self.m = m
        m.pointee.cueMix = cueMix
    }
}

/// One controller's effects. Xone-style filter on the DDJ's BEAT FX section: LEVEL/DEPTH is FREQ, the
/// 1 / 2 / MASTER switch picks where it goes, BEAT FX ON/OFF turns it on; RESO is set in the app.
/// The reverb send is the HEADPHONES MIX (CUE/MASTER) knob and follows the same switch.
@Observable final class FxModel {
    @ObservationIgnored private let p: UnsafeMutablePointer<FxParams>
    @ObservationIgnored private let suffix: String        // of the saved settings ("" = first controller)
    private func save(_ v: Any, _ k: String) { UserDefaults.standard.set(v, forKey: k + suffix) }

    /// On from the start (the knob works straight away; fully open it changes nothing); remembered.
    var on: Bool { didSet { p.pointee.on = on; save(on, "filterOn") } }
    var freq = 1.0 { didSet { p.pointee.freq = freq } }
    var reso: Double { didSet { p.pointee.reso = reso; save(reso, "filterReso") } }
    var mode: MixerModel.FilterMode { didSet { p.pointee.mode = mode.rawValue; save(mode.rawValue, "filterMode") } }
    var target: MixerModel.FilterTarget { didSet { p.pointee.target = target.rawValue; save(target.rawValue, "filterTarget") } }
    var send = 0.0 { didSet { p.pointee.send = send } }
    // the send effect: which one, and its knobs (all remembered)
    var type: MixerModel.VerbType { didSet { p.pointee.verb.type = type.rawValue; save(type.rawValue, "verbType") } }
    var mod: MixerModel.VerbMod { didSet { p.pointee.verb.mod = mod.rawValue; save(mod.rawValue, "verbMod") } }
    var mix: Double { didSet { p.pointee.verb.mix = mix; save(mix, "verbMix") } }
    var decay: Double { didSet { p.pointee.verb.decay = decay; save(decay, "verbDecay") } }
    var predelay: Double { didSet { p.pointee.verb.predelay = predelay; save(predelay, "verbPredelay") } }
    var low: Double { didSet { p.pointee.verb.low = low; save(low, "verbLow") } }
    var high: Double { didSet { p.pointee.verb.high = high; save(high, "verbHigh") } }
    var shimmer: Double { didSet { p.pointee.verb.shimmer = shimmer; save(shimmer, "verbShimmer") } }
    var time: Double { didSet { p.pointee.verb.time = time; save(time, "verbTime") } }
    /// Seconds per beat of the track the effect is on, for the echo and sweep times.
    func follow(beat: Double) { p.pointee.verb.beat = min(2, max(0.2, beat)) }
    /// Cutoff in Hz for the FREQ readout (same curve as the audio side).
    var hz: Double { 20 * pow(1000, freq) }

    init(_ p: UnsafeMutablePointer<FxParams>, suffix: String) {
        self.p = p; self.suffix = suffix
        let d = UserDefaults.standard
        on = d.object(forKey: "filterOn" + suffix) as? Bool ?? true
        reso = d.object(forKey: "filterReso" + suffix) as? Double ?? 0.3
        mode = MixerModel.FilterMode(rawValue: d.integer(forKey: "filterMode" + suffix)) ?? .lpf
        target = MixerModel.FilterTarget(rawValue: d.object(forKey: "filterTarget" + suffix) as? Int ?? 2) ?? .master
        // the second controller starts from the first one's effect settings
        func v(_ k: String, _ normal: Double) -> Double { d.object(forKey: k + suffix) as? Double ?? d.object(forKey: k) as? Double ?? normal }
        type = MixerModel.VerbType(rawValue: Int(v("verbType", 0))) ?? .plate
        mod = MixerModel.VerbMod(rawValue: Int(v("verbMod", 1))) ?? .light
        mix = v("verbMix", 0.5); decay = v("verbDecay", 0.5); predelay = v("verbPredelay", 0.15)
        low = v("verbLow", 0.5); high = v("verbHigh", 0.5); shimmer = v("verbShimmer", 0); time = v("verbTime", 0.65)
        p.pointee = FxParams(on: on, target: target.rawValue, freq: freq, reso: reso, mode: mode.rawValue, send: send,
                             verb: ReverbParams(mix: mix, decay: decay, predelay: predelay, low: low, high: high, shimmer: shimmer,
                                                type: type.rawValue, mod: mod.rawValue, time: time))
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
            updateRouting()
            if oldValue != deckCount, controllerNames[1] != nil { midi.requestControlPositions(1) }   // its faders move other decks now
        }
    }
    /// Which deck each side of the controller plays: left 0 or 2 (deck 1 / 3), right 1 or 3 (deck 2 / 4).
    var side: [Int] = [0, 1] { didSet { sidesChanged() } }
    func switchSide(_ s: Int) { if deckCount == 4 { side[s] = side[s] == s ? s + 2 : s } }
    private func sidesChanged() {
        for d in allDecks { d.other = allDecks[side[d.index % 2 == 0 ? 1 : 0]] }
        updateRouting()
    }

    /// Two controllers: the first plays decks 1 / 2, the second 3 / 4, and `side` only picks the panels on screen.
    /// In 2-deck mode both play decks 1 / 2.
    var controllerNames: [String?] = [nil, nil]
    var twoControllers: Bool { controllerNames[0] != nil && controllerNames[1] != nil }
    /// Each controller has its own half of the screen: decks, mixer channels and browser.
    var splitLayout: Bool { twoControllers && deckCount == 4 }
    /// The browser panel that loads this deck.
    private func browser(forDeck i: Int) -> Browser { library.browsers[splitLayout ? i / 2 : 0] }
    private func browser(forUnit u: Int) -> Browser { library.browsers[splitLayout ? u : 0] }
    private func deckIndex(_ unit: Int, _ ch: Int) -> Int {
        if deckCount == 2 { return ch }
        return unit == 1 ? ch + 2 : (controllerNames[1] != nil ? ch : side[ch])
    }
    /// Each controller's filter and reverb send. Without the split only the first is used, by any controller.
    let fx: [FxModel]
    private func fxModel(_ unit: Int) -> FxModel { fx[splitLayout ? unit : 0] }
    /// The FLX4 reports its 1 / 2 / 1&2 switch as channel 1 on/off and channel 2 on/off (nil: not heard yet).
    @ObservationIgnored private var flxSwitch: [[Bool?]] = [[nil, nil], [nil, nil]]
    @ObservationIgnored private var lastFxPress: (unit: Int, ch: UInt8, note: UInt8, at: Date) = (0, 0, 0, .distantPast)
    /// Without the split the second controller shares these controls: they must not jump when it is plugged in.
    @ObservationIgnored private var sharedMutedUntil = Date.distantPast
    func targetName(_ t: MixerModel.FilterTarget, _ unit: Int) -> String {
        guard splitLayout else { return t.name }
        let d = unit * 2 + 1
        return t == .master ? "\(d) + \(d + 1)" : "\(d + t.rawValue)"
    }

    // MARK: recording
    /// Seconds recorded so far, nil when not recording.
    private(set) var recordingTime: Int?
    var recordingError: String?
    func toggleRecording() {
        if recordingTime != nil { stopRecording(); return }
        recordingError = nil
        do {
            try engine.recorder.start(sampleRate: engine.outRate)
            recordingTime = 0
        } catch { recordingError = error.localizedDescription }
    }
    func stopRecording() {
        guard recordingTime != nil else { return }
        recordingTime = nil
        if let u = engine.recorder.stop() { library.status = "Saved \(u.lastPathComponent) in Music › DeckMix Recordings" }
    }
    func showRecordings() {
        try? FileManager.default.createDirectory(at: Recorder.folder, withIntermediateDirectories: true)
        if let u = engine.recorder.url, FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        else { NSWorkspace.shared.open(Recorder.folder) }
    }

    // MARK: SAMPLER levels (on screen only): 0 silent, 0.5 as made, 1 = +6 dB; remembered
    var drumLevel = UserDefaults.standard.object(forKey: "drumLevel") as? Double ?? 0.5 { didSet { samplerLevelsChanged() } }
    var noteLevel = UserDefaults.standard.object(forKey: "noteLevel") as? Double ?? 0.5 { didSet { samplerLevelsChanged() } }
    private func samplerLevelsChanged() {
        engine.sampler.gainTarget.pointee = Float(2 * drumLevel)
        engine.notes.gainTarget.pointee = 2 * noteLevel
        UserDefaults.standard.set(drumLevel, forKey: "drumLevel")
        UserDefaults.standard.set(noteLevel, forKey: "noteLevel")
    }

    // MARK: MASTER LEVEL knob
    /// The controller whose MASTER LEVEL sets the master volume: the one that is the main audio output.
    /// (Sound going elsewhere, e.g. the Mac's speakers: the first controller.) The other one's does nothing here.
    private(set) var masterUnit = 0
    @ObservationIgnored private var masterLevels: [Double?] = [nil, nil]     // last position each controller reported
    private func setMasterUnit(_ u: Int) {
        guard u != masterUnit else { return }
        masterUnit = u
        if let v = masterLevels[u] { mixer.master = v }
    }

    private func updateRouting() {
        let m = engine.master
        let jog = (deckIndex(0, 0), deckIndex(0, 1), deckIndex(1, 0), deckIndex(1, 1))
        if jog != m.pointee.jogDecks {
            m.pointee.jogDecks = jog
            for d in engine.decks { d.params.pointee.jogTouched = false }   // the release would reach another deck
        }
        let unit = controllerNames[0] == nil && controllerNames[1] != nil ? 1 : 0
        m.pointee.split = splitLayout
        m.pointee.sideL = deckIndex(unit, 0)
        m.pointee.sideR = deckIndex(unit, 1)
        ledCache = [[:], [:]]
        if controllerName != nil { decks.forEach { sendPadMode($0) } }
    }

    private func controllersChanged() {
        let hadSecond = controllerNames[1] != nil
        controllerNames = midi.names
        masterLevels = [nil, nil]                      // each reports its knobs again
        flxSwitch = [[nil, nil], [nil, nil]]
        let n = midi.names.compactMap { $0 }
        controllerName = n.count == 2 ? (n[0] == n[1] ? "2 × \(n[0])" : "\(n[0]) + \(n[1])") : n.first
        for d in engine.decks { d.params.pointee.jogTouched = false }
        shiftHeld = []
        if twoControllers && !hadSecond && deckCount == 2 { deckCount = 4 }
        updateRouting()
        guard controllerName != nil else { return }
        pickAudioDevice()
        // The DDJ can't report its pad mode, but it takes one: put it in the app's mode.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.decks.forEach { self.sendPadMode($0) } }
    }

    func swapControllers() { midi.swap() }

    let mixer: MixerModel
    let library = Library()

    var controllerName: String?
    var audioDevices: [AudioDevice] = []
    var outputDevice: AudioDevice?
    var audioError: String?
    var lastMIDI = ""
    @ObservationIgnored private var shiftHeld: Set<Int> = []      // SHIFT keys down (controller * 2 + side)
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
    @ObservationIgnored private var msb: [[UInt16: UInt8]] = [[:], [:]]   // 14-bit CC high bytes, MIDI thread only
    @ObservationIgnored private var ledCache: [[UInt16: UInt8]] = [[:], [:]]
    /// The output picked in the speaker menu, remembered: used whenever it is plugged in.
    private func pickedDevice() -> AudioDevice? {
        let d = UserDefaults.standard
        guard let name = d.string(forKey: "outputName") else { return nil }
        let uid = d.string(forKey: "outputUID") ?? ""
        // a USB device's identifier can change with the port, so then its name decides
        return audioDevices.first { !uid.isEmpty && AudioDevices.uid($0.id) == uid } ?? audioDevices.first { $0.name == name }
    }
    @ObservationIgnored private var blink = 0

    init() {
        output = AudioOutput(engine: engine)
        let dsps = engine.decks
        allDecks = (0..<4).map { DeckModel(index: $0, dsp: dsps[$0]) }
        mixer = MixerModel(engine.master)
        let mp = engine.master
        fx = [FxModel(mp.pointer(to: \.fxA)!, suffix: ""), FxModel(mp.pointer(to: \.fxB)!, suffix: "2")]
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

        samplerLevelsChanged()
        engine.recorder.onError = { [weak self] m in
            self?.stopRecording()
            self?.recordingError = "Recording stopped: \(m)"
        }
        engine.onRateChange = { [weak self] in
            guard let self, self.recordingTime != nil else { return }
            self.stopRecording()                                  // go on in a new file at the new rate
            DispatchQueue.main.async { self.toggleRecording() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stopRecording()
        }
        midi.onMessage = { [weak self] u, s, d1, d2 in self?.midiIn(u, s, d1, d2) }
        midi.onConnectionChange = { [weak self] in self?.controllersChanged() }
        midi.onPositionQuery = { [weak self] u in
            self?.restoreUnreported(u)
            if u == 1 { self?.sharedMutedUntil = Date().addingTimeInterval(1.5) }
        }
        // snapshots (--snapshot) never touch the DDJ or the audio device: the real app may be playing
        if !snapshotMode { midi.connect() }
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
            switch ch {
            case "+", "=": self.zoomWaveforms(-1); return nil
            case "-", "_": self.zoomWaveforms(1); return nil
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

    /// One step in (-1: fewer seconds across) or out (1).
    private func zoomWaveforms(_ step: Int) {
        let steps = AppModel.zoomSteps
        let i = steps.firstIndex { $0 >= zoomSeconds } ?? steps.count - 1
        zoomSeconds = step < 0 ? steps[max(0, i - 1)] : steps[min(steps.count - 1, steps[i] > zoomSeconds ? i : i + 1)]
    }

    // MARK: audio devices

    func pickAudioDevice() {
        audioDevices = AudioDevices.all()
        if let d = pickedDevice() {
            useOutput(d)
            return
        }
        let ddjs = audioDevices.filter { d in MIDIManager.match.contains { d.name.localizedCaseInsensitiveContains($0) } }
        // stay on the DDJ in use when a second one is plugged in; otherwise the first controller's
        let ddj = ddjs.first { $0.id == outputDevice?.id }
            ?? ddjs.first { d in controllerNames[0].map { d.name.localizedCaseInsensitiveContains($0) } ?? false }
            ?? ddjs.first
        let def = audioDevices.first { $0.id == AudioDevices.defaultOutput() } ?? audioDevices.first
        if let d = ddj ?? def { useOutput(d) }
    }

    /// Audio device of the controller in each slot.
    private func controllerDevices() -> [AudioDevice?] {
        var left = audioDevices
        return controllerNames.map { name in
            guard let name, let i = left.firstIndex(where: { $0.name.localizedCaseInsensitiveContains(name) }) else { return nil }
            return left.remove(at: i)                 // two of the same model: one each
        }
    }

    /// Plays on this device, and when it is one of two controllers', also into the other one's headphones.
    private func useOutput(_ d: AudioDevice) {
        let devs = controllerDevices()
        let unit = devs.firstIndex { $0?.id == d.id }
        engine.master.pointee.mainUnit = unit ?? 0
        setMasterUnit(unit ?? (controllerNames[0] == nil && controllerNames[1] != nil ? 1 : 0))
        let second = unit.flatMap { devs[1 - $0] }
        if d.id != outputDevice?.id || second?.id != output.second?.id { startAudio(d, second: second) }
    }

    func chooseOutput(_ d: AudioDevice) {
        UserDefaults.standard.set(d.name, forKey: "outputName")
        UserDefaults.standard.set(AudioDevices.uid(d.id), forKey: "outputUID")
        useOutput(d)
    }

    private func startAudio(_ d: AudioDevice, second: AudioDevice?) {
        do {
            try output.start(d, second: second)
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
            }
            self.pickAudioDevice()
        }
    }

    // MARK: loading

    func loadSelected(to deck: Int) {
        guard let t = browser(forDeck: deck).selectedTrack else { return }
        allDecks[deck].load(t)
    }

    /// Double-click: the first deck that is not playing.
    func loadToFreeDeck(_ t: Track, among decks: [DeckModel]) {
        if let d = decks.first(where: { !$0.playing && $0.track == nil }) ?? decks.first(where: { !$0.playing }) {
            d.load(t)
        }
    }

    func load(url: URL, to deck: Int) {
        let t = library.track(for: url) ?? Track(url: url, title: url.deletingPathExtension().lastPathComponent)
        allDecks[deck].load(t)
    }

    // MARK: MIDI in (CoreMIDI thread)

    private func midiIn(_ unit: Int, _ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        let type = status & 0xF0
        let ch = status & 0x0F
        let text = String(format: "%02X %02X %02X", status, d1, d2)

        // Time-critical: jog wheels go straight to the audio parameters.
        let jog = engine.master.pointee.jogDecks
        let sideIndex = unit == 0 ? (ch == 0 ? jog.0 : jog.1) : (ch == 0 ? jog.2 : jog.3)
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
                DispatchQueue.main.async { self.browser(forUnit: unit).browse(delta); self.lastMIDI = text }
                return
            }
            var cc = d1
            var value: Int
            let key = UInt16(status) << 8
            if d1 < 0x20 {
                msb[unit][key | UInt16(d1)] = d2
                value = Int(d2) << 7
            } else if d1 < 0x40 {
                cc = d1 - 0x20
                value = Int(msb[unit][key | UInt16(cc)] ?? 0) << 7 | Int(d2)
            } else {
                value = Int(d2) << 7
            }
            let v = Double(value) / 16383
            DispatchQueue.main.async { self.control(unit, ch: ch, cc: cc, v: v, raw: value); self.lastMIDI = text }
        } else if type == 0x90 || type == 0x80 {
            let on = type == 0x90 && d2 > 0
            DispatchQueue.main.async { self.button(unit, ch: ch, note: d1, on: on); self.lastMIDI = text }
        }
    }

    /// Knob with a centre detent: snap near the middle to exactly flat.
    private func detent(_ v: Double) -> Double { abs(v - 0.5) < 0.012 ? 0.5 : v }

    private func control(_ unit: Int, ch: UInt8, cc: UInt8, v: Double, raw: Int) {
        let key = Int(0xB0 | ch) << 8 | Int(cc)
        let muted = unit == 1 && !splitLayout && Date() < sharedMutedUntil
        if key == masterCC {
            masterLevels[unit] = v
            remember(v, "master", unit)
            if unit == masterUnit { mixer.master = v }
            return
        }
        if ch <= 1 {
            let d = allDecks[deckIndex(unit, Int(ch))]
            switch cc {
            case DDJ400.tempo: d.setPitchFader((Double(raw) - 8192) / 8192)
            case FLX4.shiftTempo where isFLX(unit): d.setPitchFader((Double(raw) - 8192) / 8192)   // moved with SHIFT held
            case DDJ400.trim: d.trim = detent(v)
            case DDJ400.knobHigh: d.eqHigh = detent(v)      // HIGH → HIGH
            case DDJ400.knobMid: d.eqHiMid = detent(v)      // MID  → HI MID
            case DDJ400.knobLow: d.eqLoMid = detent(v)      // LOW  → LO MID
            case DDJ400.channelFader: d.fader = v
            default: break
            }
        } else if ch == 4 || ch == 5 {   // 5: the DDJ-FLX4 with its switch on channel 2
            if cc == DDJ400.beatFxLevel, !muted { fxModel(unit).freq = v }
        } else if ch == 6 {
            switch cc {
            case FLX4.shiftBrowse where isFLX(unit):       // SHIFT + browse: waveform zoom, as in rekordbox
                let d = raw >> 7
                zoomWaveforms(d < 64 ? -1 : 1)
            case DDJ400.headphoneLevel:                    // HEADPHONES LEVEL: this controller's PHONES
                remember(v, "phones", unit)
                setPhones(unit, v)
            case DDJ400.headphoneMix where isFLX(unit):    // FLX4: CUE/MASTER is its own headphones' CUE MIX
                remember(v, "cuemix", unit)
                setCueMix(unit, v)
            case DDJ400.filterCh1: allDecks[deckIndex(unit, 0)].eqLow = detent(v)   // FILTER → LOW
            case DDJ400.filterCh2: allDecks[deckIndex(unit, 1)].eqLow = detent(v)
            // reverb send: CUE/MASTER, on the FLX4 MIC LEVEL; the DDJ-400's cue mix is set in the app
            case DDJ400.headphoneMix where !isFLX(unit), FLX4.micLevel where isFLX(unit):
                remember(v, "send", unit)
                if !muted { fxModel(unit).send = v }
            default: break
            }
        }
    }

    /// DDJ-400: the switch position it moved to. FLX4: channel 1 or 2 went on or off, both on = 1&2.
    private func fxSwitchMoved(_ unit: Int, _ note: UInt8, on: Bool) {
        let t: MixerModel.FilterTarget
        if isFLX(unit), note != DDJ400.beatFxMaster {
            let c = note == DDJ400.beatFxCh1 ? 0 : 1
            flxSwitch[unit][c] = on
            // one of the two is always on, so what one says tells the other while that is still unheard
            let other = flxSwitch[unit][1 - c] ?? true
            if on { t = other ? .master : (c == 0 ? .ch1 : .ch2) }
            else if other { t = c == 0 ? .ch2 : .ch1 }
            else { return }                       // between two positions
        } else {
            guard on else { return }
            t = note == DDJ400.beatFxCh1 ? .ch1 : note == DDJ400.beatFxCh2 ? .ch2 : .master
        }
        let muted = unit == 1 && !splitLayout && Date() < sharedMutedUntil
        if !muted { fxModel(unit).target = t }
    }

    /// MIC LEVEL (reverb send), CUE/MASTER and MASTER LEVEL are missing from the FLX4's report: their last positions are
    /// remembered for each controller and used until the knob moves.
    private func remember(_ v: Double, _ knob: String, _ unit: Int) {
        if let n = controllerNames[unit] { UserDefaults.standard.set(v, forKey: "knob.\(n).\(knob)") }
    }
    private func setCueMix(_ unit: Int, _ v: Double) {
        if splitLayout && unit == 1 { mixer.cueMix2 = v } else { mixer.cueMix = v }
    }
    private func setPhones(_ unit: Int, _ v: Double) {
        if splitLayout && unit == 1 { mixer.headphones2 = v } else { mixer.headphones = v }
    }
    private func restoreUnreported(_ unit: Int) {
        guard let n = controllerNames[unit] else { return }
        let d = UserDefaults.standard
        if let v = d.object(forKey: "knob.\(n).phones") as? Double { setPhones(unit, v) }
        if isFLX(unit), let v = d.object(forKey: "knob.\(n).cuemix") as? Double { setCueMix(unit, v) }
        if splitLayout || unit == 0, let v = d.object(forKey: "knob.\(n).send") as? Double { fxModel(unit).send = v }
        if masterLevels[unit] == nil, let v = d.object(forKey: "knob.\(n).master") as? Double {
            masterLevels[unit] = v
            if unit == masterUnit { mixer.master = v }
        }
    }

    /// The knob that sets this side's reverb send, for the screen.
    func sendKnobName(_ unit: Int) -> String { isFLX(unit) ? "MIC LEVEL" : "CUE/MASTER" }
    private func isFLX(_ unit: Int) -> Bool { controllerNames[unit]?.localizedCaseInsensitiveContains("FLX") == true }
    /// Every pad mode key of the FLX4, with the mode it means here.
    private static let flxModeKeys: [(note: UInt8, mode: DeckModel.PadMode?)] = [
        (DDJ400.modeHotCue, .hotCue), (DDJ400.modeBeatJump, .beatJump), (DDJ400.modeSampler, .sampler),
        (DDJ400.modeBeatLoop, .beatLoop), (FLX4.padFX1, .beatLoop), (0x69, nil), (0x6B, nil), (0x6F, nil),
    ]

    private func button(_ unit: Int, ch: UInt8, note: UInt8, on: Bool) {
        if ch <= 1, isFLX(unit), AppModel.flxModeKeys.contains(where: { $0.note == note }) {
            // the FLX4 changes these lights by itself when pressed: set them all again
            for k in AppModel.flxModeKeys { ledCache[unit][UInt16(0x90 | ch) << 8 | UInt16(k.note)] = nil }
        }
        if ch <= 1 {
            let d = allDecks[deckIndex(unit, Int(ch))]
            switch note {
            case DDJ400.play: if on { d.playPause() }
            case DDJ400.cue: on ? d.cueDown() : d.cueUp()
            case DDJ400.shiftCue: if on { d.jumpToStart() }
            case DDJ400.loopIn: if on { d.setLoopIn() }
            case DDJ400.loopOut: if on { d.setLoopOut() }
            case DDJ400.reloopExit:
                // FLX4: this key is 4 BEAT/EXIT (a 4-beat loop, or out of the loop); RELOOP is with SHIFT
                if on { isFLX(unit) && !d.loopActive ? d.beatLoop(4) : d.reloopExit() }
            case DDJ400.reloopStop: if on { d.reloopExit(); if !isFLX(unit) { d.playing = false } }
            case FLX4.shiftPlay where isFLX(unit): if on { d.playPause() }
            case FLX4.padFX1 where isFLX(unit): if on { d.setModeFromDevice(.beatLoop) }   // where the DDJ-400 has BEAT LOOP
            case DDJ400.callLeft: if on { d.loopActive ? d.resizeLoop(0.5) : d.beatJump(-4) }
            case DDJ400.callRight: if on { d.loopActive ? d.resizeLoop(2) : d.beatJump(4) }
            case DDJ400.quickJumpBack: if on { d.beatJump(-16) }
            case DDJ400.quickJumpFwd: if on { d.beatJump(16) }
            case DDJ400.headphoneCue: if on { d.pfl.toggle() }
            case DDJ400.sync:
                // either SHIFT of this controller: tempo range (some send the plain note, not 0x60)
                if on { shiftHeld.contains { $0 / 2 == unit } ? d.cycleRange() : d.syncPressed() }
            case DDJ400.syncLong: if on { setMaster(d.index) }
            case DDJ400.modeHotCue: if on { d.setModeFromDevice(.hotCue) }
            case DDJ400.modeBeatLoop: if on { d.setModeFromDevice(.beatLoop) }
            case DDJ400.modeBeatJump: if on { d.padMode == .beatJump ? d.flipJumpPage() : d.setModeFromDevice(.beatJump) }
            case DDJ400.modeSampler: if on { d.setModeFromDevice(.sampler) }
            case DDJ400.shiftSync: if on { d.cycleRange() }
            case DDJ400.quantize: if on { d.quantize.toggle() }
            case DDJ400.shift:
                if on { shiftHeld.insert(unit * 2 + Int(ch)) } else { shiftHeld.remove(unit * 2 + Int(ch)) }
            default: break
            }
        } else if ch == 4 || ch == 5 {
            if [DDJ400.beatFxCh1, DDJ400.beatFxCh2, DDJ400.beatFxMaster].contains(note) {
                // the FLX4 has two effect units: its switch at 1 / 1&2 is note 0x10 on the first one's channel, at
                // 2 / 1&2 note 0x11 on the second one's; the other combinations are always off and mean nothing
                if isFLX(unit), !(ch == 4 && note == DDJ400.beatFxCh1), !(ch == 5 && note == DDJ400.beatFxCh2) { return }
                fxSwitchMoved(unit, note, on: on); return
            }
            guard on else { return }
            // the FLX4 at 1&2 can send a press on both effect channels: count it once
            let last = lastFxPress
            lastFxPress = (unit, ch, note, Date())
            if last.unit == unit, last.note == note, last.ch != ch, Date().timeIntervalSince(last.at) < 0.1 { return }
            let f = fxModel(unit)
            switch note {
            case DDJ400.beatFxOn: f.on.toggle()
            case DDJ400.beatFxShiftOn: f.on = false
            case DDJ400.beatLeft: f.mode = MixerModel.FilterMode(rawValue: max(0, f.mode.rawValue - 1))!
            case FLX4.fxSelect: f.mode = MixerModel.FilterMode(rawValue: (f.mode.rawValue + 1) % 3)!
            case FLX4.fxSelectBack: f.mode = MixerModel.FilterMode(rawValue: (f.mode.rawValue + 2) % 3)!
            case DDJ400.beatRight: f.mode = MixerModel.FilterMode(rawValue: min(2, f.mode.rawValue + 1))!
            default: break
            }
        } else if ch == 6 {
            switch note {
            case DDJ400.loadDeck1: if on { loadSelected(to: deckIndex(unit, 0)) }
            case DDJ400.loadDeck2: if on { loadSelected(to: deckIndex(unit, 1)) }
            case DDJ400.browsePress: if on { browser(forUnit: unit).browsePress() }
            case DDJ400.browseShift: if on { browser(forUnit: unit).browseBack() }
            default: break
            }
        } else if ch >= DDJ400.padsDeck1 && ch <= DDJ400.padsDeck2Shift {
            let deck = ch < DDJ400.padsDeck2 ? 0 : 1
            let shifted = ch == DDJ400.padsDeck1Shift || ch == DDJ400.padsDeck2Shift
            let d = allDecks[deckIndex(unit, deck)]
            let pad = Int(note & 0x0F)
            let mode: DeckModel.PadMode?
            switch note & 0xF0 {
            case 0x00: mode = .hotCue
            case 0x20: mode = .beatJump
            case 0x30: mode = .sampler
            case 0x60: mode = .beatLoop
            default: mode = nil
            }
            if isFLX(unit) {
                // the FLX4 can't be told which pad mode to be in, so its pads always do what the app shows
                if pad < 8 { on ? d.padDown(pad, shifted: shifted) : d.padUp(pad) }
                if !on { ledCache[unit][UInt16(0x90 | ch) << 8 | UInt16(note)] = nil }     // it may have changed the light itself
            } else if let mode, pad < 8 {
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
        for u in 0..<2 where controllerNames[u] != nil && !isFLX(u) {     // the FLX4 only gets lights (tick)
            for ch in 0..<2 where deckIndex(u, ch) == d.index { midi.send(u, [0x90 | UInt8(ch), note, 0x7F]) }
        }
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
        keepAwake(decks.contains { $0.playing } || recordingTime != nil)
        if recordingTime != nil {
            let s = Int(engine.recorder.seconds)
            if s != recordingTime { recordingTime = s }
        }
        for u in 0..<(splitLayout ? 2 : 1) { fx[u].follow(beat: effectBeat(u)) }
        guard controllerName != nil else { return }
        blink += 1
        let blinkOn = (blink / 8) % 2 == 0
        for u in 0..<2 where controllerNames[u] != nil {
            let flx = isFLX(u)
            for st: UInt8 in flx ? [0x94, 0x95] : [0x94] {
                led(u, st, DDJ400.beatFxOn, fxModel(u).on)
                led(u, st, DDJ400.beatFxShiftOn, fxModel(u).on)
            }
            for s in 0..<2 {
                let d = allDecks[deckIndex(u, s)]
                let ch = UInt8(s)
                led(u, 0x90 | ch, DDJ400.vinylMode, true)
                led(u, 0x90 | ch, DDJ400.play, d.playing || (d.hasTrack && !d.playing && blinkOn))
                led(u, 0x90 | ch, DDJ400.cue, d.hasTrack && (d.atCue || (!d.playing && blinkOn)))
                led(u, 0x90 | ch, DDJ400.headphoneCue, d.pfl)
                led(u, 0x90 | ch, DDJ400.sync, d.syncOn)
                led(u, 0x90 | ch, DDJ400.loopIn, d.loopActive)
                led(u, 0x90 | ch, DDJ400.loopOut, d.loopActive)
                led(u, 0x90 | ch, DDJ400.reloopExit, flx ? d.loopActive : d.loopIn != nil && d.loopOut != nil)
                if flx { led(u, 0x90 | ch, DDJ400.reloopStop, d.loopIn != nil && d.loopOut != nil) }
                let padCh = 0x90 | (s == 0 ? DDJ400.padsDeck1 : DDJ400.padsDeck2)
                let loopLen = d.loopActive ? (d.loopOut ?? 0) - (d.loopIn ?? 0) : 0
                func loopLit(_ i: Int) -> Bool { loopLen > 0 && abs(loopLen - DeckModel.loopBeats[i] * (d.beatLength ?? 0.5)) < 0.002 }
                if flx {
                    for k in AppModel.flxModeKeys { led(u, 0x90 | ch, k.note, k.mode == d.padMode) }
                    // whichever mode the FLX4 thinks it is in, its pads show the app's (with SHIFT held too)
                    for i in 0..<8 {
                        let on: Bool
                        switch d.padMode {
                        case .hotCue: on = d.hotCues[i] != nil
                        case .beatLoop: on = loopLit(i)
                        case .beatJump: on = d.litPad == i      // dark, lit only while pressed
                        case .sampler: on = true
                        }
                        for bank: UInt8 in stride(from: 0x00, through: 0x70, by: 0x10) {
                            led(u, padCh, bank + UInt8(i), on)
                            led(u, padCh + 1, bank + UInt8(i), on)
                        }
                    }
                } else {
                    for i in 0..<8 {
                        led(u, padCh, UInt8(i), d.hotCues[i] != nil)
                        led(u, padCh, 0x30 + UInt8(i), true)                     // sampler: every slot has a sound
                        led(u, padCh, 0x60 + UInt8(i), loopLit(i))
                    }
                }
                let lvl = max(d.p.pointee.meterL, d.p.pointee.meterR)
                let db = 20 * log10(max(lvl, 1e-5))
                let vu = UInt8(max(0, min(127, (Double(db) + 42) / 42 * 127)))
                send(u, 0xB0 | ch, DDJ400.vuMeter, vu)
            }
        }
    }

    /// Beat length for a controller's effect: the deck it is on; on both, the tempo master if it is one of them,
    /// else the one playing.
    private func effectBeat(_ u: Int) -> Double {
        var on = splitLayout ? [allDecks[u * 2], allDecks[u * 2 + 1]] : decks
        switch fx[u].target {
        case .ch1: on = [splitLayout ? on[0] : allDecks[engine.master.pointee.sideL]]
        case .ch2: on = [splitLayout ? on[1] : allDecks[engine.master.pointee.sideR]]
        case .master: break
        }
        let d = on.first { $0.isMaster && $0.playing } ?? on.first { $0.playing && $0.bpm != nil } ?? on.first { $0.bpm != nil }
        return d?.currentBPM.map { 60 / max(1, $0) } ?? 0.5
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

    private func led(_ unit: Int, _ status: UInt8, _ note: UInt8, _ on: Bool) { send(unit, status, note, on ? 0x7F : 0x00) }

    private func send(_ unit: Int, _ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        let key = UInt16(status) << 8 | UInt16(d1)
        if ledCache[unit][key] == d2 { return }
        ledCache[unit][key] = d2
        midi.send(unit, [status, d1, d2])
    }
}
