import AudioToolbox
import CoreAudio
import Foundation
import os

/// Decoded track in memory (stereo float, file sample rate).
final class TrackBuffer {
    let l: UnsafeMutablePointer<Float>
    let r: UnsafeMutablePointer<Float>
    let frames: Int
    let sampleRate: Double
    init(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        self.l = l; self.r = r; self.frames = frames; self.sampleRate = sampleRate
    }
    deinit { l.deallocate(); r.deallocate() }
}

/// Shared between the UI/MIDI threads and the audio thread.
/// Each field has one writer; counters (`…Seq`, `…Total`) only grow so nothing gets lost.
struct DeckParams {
    // written by UI / MIDI
    var playing = false
    var pitch = 0.0                // 0.05 = +5 %
    var trim = 0.5, fader = 1.0
    var eqLow = 0.5, eqLoMid = 0.5, eqHiMid = 0.5, eqHigh = 0.5
    var pfl = false
    var seekSeq = 0, seekTarget = 0.0        // source frames
    var loopActive = false, loopStart = 0.0, loopEnd = 0.0
    var jogTouched = false, vinyl = true
    var jogScale = 0.5             // jog wheel sensitivity (1 = one turn moves 1.8 s)
    var jogTotal = 0, bendTotal = 0, searchTotal = 0   // MIDI ticks
    var mouseHold = false, mouseScrub = 0.0  // mouse held on the big waveform: stops the record; drag moves it (source frames)
    // written by audio
    var position = 0.0             // source frames
    var meterL: Float = 0, meterR: Float = 0
}

struct DeckAudioState {
    var pos = 0.0, rate = 0.0, gate = 0.0
    var lastSeekSeq = 0, lastJog = 0, lastBend = 0, lastSearch = 0, lastMouse = 0.0
    var scratchTarget = 0.0, touched = false, nudge = 0.0
    var coasting = false           // released after a fling (backspin): keeps its momentum, then slows
    var coastRate = 0.0            // playback speed while coasting
    var handV = 0.0, wheelV = 0.0  // how fast the hand (touched) and the free platter (untouched) turn, as playback speed
    var eq = XoneEQ()
    var lowG = 1.0, highG = 1.0, trimG = 1.0
}

struct MasterParams {
    var master = 0.8, cueMix = 0.5, headphones = 0.7
    // filter (BEAT FX section): on, where (0 = ch 1, 1 = ch 2, 2 = master), FREQ, RESO, mode (0 LPF, 1 BPF, 2 HPF)
    var fxOn = false, fxTarget = 2, fxFreq = 1.0, fxReso = 0.3, fxMode = 0
    /// Decks the controller's left and right side play (4-deck mode: 0 or 2, 1 or 3); the 1 / 2 switch means these.
    var sideL = 0, sideR = 1
    var fx = XoneFilter()          // audio thread only
    var reverb = ReverbParams()
    var rvW0 = 0.0, rvW1 = 0.0, rvWM = 1.0   // audio thread: smoothed send source (follows fxTarget)
    var meterL: Float = 0, meterR: Float = 0
    // audio-thread smoothing
    var gA = 1.0, gB = 1.0, gC = 1.0, gD = 1.0, gM = 0.8
}

final class DeckDSP {
    let params = UnsafeMutablePointer<DeckParams>.allocate(capacity: 1)
    let st = UnsafeMutablePointer<DeckAudioState>.allocate(capacity: 1)
    private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    static let maxBlock = 4096
    let outL = UnsafeMutablePointer<Float>.allocate(capacity: DeckDSP.maxBlock)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: DeckDSP.maxBlock)

    // guarded by `lock`
    private var bufL: UnsafeMutablePointer<Float>?
    private var bufR: UnsafeMutablePointer<Float>?
    private var frames = 0
    private var srcRate = 44_100.0
    private var current: TrackBuffer?

    init(outRate: Double) {
        params.initialize(to: DeckParams())
        st.initialize(to: DeckAudioState())
        lock.initialize(to: os_unfair_lock())
        st.pointee.eq.setup(sampleRate: outRate)
        outL.initialize(repeating: 0, count: DeckDSP.maxBlock)
        outR.initialize(repeating: 0, count: DeckDSP.maxBlock)
    }

    func setOutputRate(_ sr: Double) {
        os_unfair_lock_lock(lock)
        st.pointee.eq.setup(sampleRate: sr)
        os_unfair_lock_unlock(lock)
    }

    /// Swap in a new track. The old one is freed after the audio thread lets go of it.
    func swap(_ buffer: TrackBuffer?, startAt frame: Double) {
        var old: TrackBuffer?
        os_unfair_lock_lock(lock)
        old = current
        current = buffer
        bufL = buffer?.l; bufR = buffer?.r
        frames = buffer?.frames ?? 0
        srcRate = buffer?.sampleRate ?? 44_100
        st.pointee.pos = frame
        st.pointee.rate = 0
        st.pointee.scratchTarget = frame
        st.pointee.lastSeekSeq = params.pointee.seekSeq
        params.pointee.position = frame
        params.pointee.loopActive = false
        os_unfair_lock_unlock(lock)
        _ = old // released here, on the caller's thread
    }

    @inline(__always) private static func hermite(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, _ f: Double) -> Double {
        let a = Double(y0), b = Double(y1), c = Double(y2), d = Double(y3)
        let c1 = 0.5 * (c - a)
        let c2 = a - 2.5 * b + 2 * c - 0.5 * d
        let c3 = 0.5 * (d - a) + 1.5 * (b - c)
        return ((c3 * f + c2) * f + c1) * f + b
    }

    /// Renders `n` frames into outL/outR (post trim + EQ, pre fader). Audio thread only.
    func render(_ n: Int, outRate: Double) {
        guard os_unfair_lock_trylock(lock) else { silence(n); return }
        defer { os_unfair_lock_unlock(lock) }
        guard let L = bufL, let R = bufR, frames > 1 else { silence(n); return }

        let p = params, s = st
        let total = Double(frames)
        let last = frames - 1

        if p.pointee.seekSeq != s.pointee.lastSeekSeq {
            s.pointee.lastSeekSeq = p.pointee.seekSeq
            s.pointee.pos = min(max(0, p.pointee.seekTarget), total - 1)
            s.pointee.scratchTarget = s.pointee.pos
        }

        // Jog wheel: 720 ticks per turn, one turn = 1.8 s of audio (33 1/3 rpm).
        let js = p.pointee.jogScale
        let framesPerTick = srcRate * 1.8 / 720 * js
        // Hand on the platter (vinyl): Medium sensitivity is a real record, one turn = 1.8 s, as in rekordbox
        let scratchPerTick = srcRate * 1.8 / 720 * js * 2
        let jt = p.pointee.jogTotal, dj = jt - s.pointee.lastJog; s.pointee.lastJog = jt
        let bt = p.pointee.bendTotal, db = bt - s.pointee.lastBend; s.pointee.lastBend = bt
        let qt = p.pointee.searchTotal, dq = qt - s.pointee.lastSearch; s.pointee.lastSearch = qt
        let mt = p.pointee.mouseScrub, dm = mt - s.pointee.lastMouse; s.pointee.lastMouse = mt
        // SHIFT + jog: search through the track; one turn moves through a sixth of it (at least 20 s)
        if dq != 0 {
            let perTurn = max(srcRate * 20, total / 6)
            s.pointee.pos = min(max(0, s.pointee.pos + Double(dq) * perTurn / 720), total - 1)
            s.pointee.scratchTarget = s.pointee.pos
            s.pointee.coasting = false
        }

        let playing = p.pointee.playing
        let speed = srcRate / outRate
        var target: Double
        var k = 0.004
        let normalRate = playing ? max(0, 1 + p.pointee.pitch) * speed : 0
        // hand and platter speed in playback terms, averaged over ~30 ms
        let av = 1 - exp(-Double(n) / (outRate * 0.03))
        s.pointee.handV += ((Double(dj) * scratchPerTick + dm) / Double(n) - s.pointee.handV) * av
        s.pointee.wheelV += (Double(db) * scratchPerTick / Double(n) - s.pointee.wheelV) * av
        if (p.pointee.jogTouched && p.pointee.vinyl) || p.pointee.mouseHold {
            s.pointee.coasting = false
            if !s.pointee.touched { s.pointee.touched = true; s.pointee.scratchTarget = s.pointee.pos; s.pointee.handV = 0 }
            s.pointee.scratchTarget += Double(dj) * scratchPerTick + dm
            target = (s.pointee.scratchTarget - s.pointee.pos) / Double(n) / 2.5
            target = min(max(target, -6), 6)
            k = 0.01
        } else if s.pointee.coasting || (s.pointee.touched && abs(s.pointee.handV - normalRate) > 2.5 * speed) {
            // Backspin / fling: let go while your hand is still moving the platter fast and the record keeps
            // going the way your hand moved it. While the platter itself keeps spinning it carries the record;
            // after that it slows like a real deck (about 1 s from 3x), then the motor brings back play speed.
            if !s.pointee.coasting {
                s.pointee.coasting = true
                s.pointee.coastRate = min(max(s.pointee.handV, -6), 6)
            }
            s.pointee.touched = false
            var c = s.pointee.coastRate
            let w = s.pointee.wheelV
            if (c - normalRate) * (w - normalRate) > 0 && abs(w - normalRate) > abs(c - normalRate) * 0.9 {
                c = w                                                   // the free platter still spins it
            } else {
                let step = 3.0 * speed * Double(n) / outRate
                c = c < normalRate ? min(normalRate, c + step) : max(normalRate, c - step)
            }
            s.pointee.coastRate = c
            target = c
            k = 0.05
            if abs(c - normalRate) < 0.001 { s.pointee.coasting = false }
            s.pointee.nudge = 0
        } else {
            s.pointee.touched = false
            if playing {
                s.pointee.nudge += Double(db + dj) * 0.0025 * js
                s.pointee.nudge = min(max(s.pointee.nudge, -0.6), 0.6)
                target = max(0, 1 + p.pointee.pitch + s.pointee.nudge) * speed
            } else {
                // turning the platter while paused = frame search
                s.pointee.pos = min(max(0, s.pointee.pos + Double(db + dj) * framesPerTick), total - 1)
                s.pointee.nudge = 0
                target = 0
            }
            s.pointee.nudge *= pow(0.5, Double(n) / (outRate * 0.06))
        }

        // EQ / trim targets
        let lowT = EQCurve.killGain(p.pointee.eqLow)
        let highT = EQCurve.killGain(p.pointee.eqHigh)
        let trimT = EQCurve.trimGain(p.pointee.trim)
        s.pointee.eq.setMids(loDb: EQCurve.midDb(p.pointee.eqLoMid), hiDb: EQCurve.midDb(p.pointee.eqHiMid))

        let loopOn = p.pointee.loopActive
        let ls = p.pointee.loopStart, le = p.pointee.loopEnd
        let loopLen = le - ls

        var pos = s.pointee.pos, rate = s.pointee.rate, gate = s.pointee.gate
        var lowG = s.pointee.lowG, highG = s.pointee.highG, trimG = s.pointee.trimG
        var peakL: Float = 0, peakR: Float = 0
        let gs = 0.002

        for i in 0..<n {
            rate += (target - rate) * k
            let gateT: Double = abs(rate) > 0.002 ? 1 : 0
            gate += (gateT - gate) * 0.003
            lowG += (lowT - lowG) * gs
            highG += (highT - highG) * gs
            trimG += (trimT - trimG) * gs

            var xl = 0.0, xr = 0.0
            if gate > 0.0001 {
                let i0 = Int(pos)
                let f = pos - Double(i0)
                let im = max(i0 - 1, 0), i1 = min(i0 + 1, last), i2 = min(i0 + 2, last)
                xl = DeckDSP.hermite(L[im], L[i0], L[i1], L[i2], f) * gate
                xr = DeckDSP.hermite(R[im], R[i0], R[i1], R[i2], f) * gate
            }
            var np = pos + rate
            if loopOn && loopLen > 1 && rate > 0 && pos < le && np >= le { np -= loopLen }
            if np < 0 { np = 0 } else if np > total - 1 { np = total - 1 }
            pos = np

            let yl = s.pointee.eq.l.process(xl * trimG, low: lowG, high: highG)
            let yr = s.pointee.eq.r.process(xr * trimG, low: lowG, high: highG)
            let fl = Float(yl), fr = Float(yr)
            outL[i] = fl; outR[i] = fr
            peakL = max(peakL, abs(fl)); peakR = max(peakR, abs(fr))
        }

        s.pointee.pos = pos; s.pointee.rate = rate; s.pointee.gate = gate
        s.pointee.lowG = lowG; s.pointee.highG = highG; s.pointee.trimG = trimG
        p.pointee.position = pos
        let decay = Float(pow(0.5, Double(n) / (outRate * 0.25)))
        p.pointee.meterL = max(peakL, p.pointee.meterL * decay)
        p.pointee.meterR = max(peakR, p.pointee.meterR * decay)
    }

    private func silence(_ n: Int) {
        outL.update(repeating: 0, count: n)
        outR.update(repeating: 0, count: n)
        params.pointee.meterL *= 0.9; params.pointee.meterR *= 0.9
    }
}

/// Two decks, the mixer, master and headphone cue. Rendered from the output unit's callback.
final class MixEngine {
    let decks: [DeckDSP]
    let master = UnsafeMutablePointer<MasterParams>.allocate(capacity: 1)
    private(set) var outRate: Double
    let reverb: Reverb
    let sampler: Sampler
    let notes: NoteSynth

    init(outRate: Double = 48_000) {
        self.outRate = outRate
        decks = (0..<4).map { _ in DeckDSP(outRate: outRate) }   // decks 3 and 4 are silent in 2-deck mode
        reverb = Reverb(sampleRate: outRate)
        sampler = Sampler(sampleRate: outRate)
        notes = NoteSynth(sampleRate: outRate)
        master.initialize(to: MasterParams())
    }

    func setOutputRate(_ sr: Double) {
        outRate = sr
        decks.forEach { $0.setOutputRate(sr) }
        reverb.setSampleRate(sr)
        sampler.setSampleRate(sr)
        notes.setSampleRate(sr)
    }

    /// Fills up to 4 channels: 1/2 master, 3/4 headphones (DDJ-400 layout).
    func render(_ n: Int, channels: [UnsafeMutablePointer<Float>?]) {
        var done = 0
        while done < n {
            let c = min(DeckDSP.maxBlock, n - done)
            renderChunk(c, offset: done, channels: channels)
            done += c
        }
    }

    private func renderChunk(_ n: Int, offset: Int, channels: [UnsafeMutablePointer<Float>?]) {
        let d0 = decks[0], d1 = decks[1], d2 = decks[2], d3 = decks[3]
        d0.render(n, outRate: outRate)
        d1.render(n, outRate: outRate)
        d2.render(n, outRate: outRate)
        d3.render(n, outRate: outRate)
        let m = master
        let tA = EQCurve.faderGain(d0.params.pointee.fader)
        let tB = EQCurve.faderGain(d1.params.pointee.fader)
        let tC = EQCurve.faderGain(d2.params.pointee.fader)
        let tD = EQCurve.faderGain(d3.params.pointee.fader)
        let tM = m.pointee.master
        let gA0 = m.pointee.gA, gB0 = m.pointee.gB, gC0 = m.pointee.gC, gD0 = m.pointee.gD, gM0 = m.pointee.gM
        let pflA = d0.params.pointee.pfl, pflB = d1.params.pointee.pfl
        let pflC = d2.params.pointee.pfl, pflD = d3.params.pointee.pfl
        let mix = m.pointee.cueMix, hp = m.pointee.headphones
        let inv = 1 / Double(n)
        let fxOn = m.pointee.fxOn, fxTarget = m.pointee.fxTarget, fxFreq = m.pointee.fxFreq
        let fxReso = m.pointee.fxReso, fxMode = m.pointee.fxMode, sr = outRate
        // the 1 / 2 switch picks the deck on the controller's left / right side
        let sideL = m.pointee.sideL, sideR = m.pointee.sideR
        let route = fxTarget == 2 ? 4 : (fxTarget == 0 ? sideL : sideR)   // deck index, 4 = master
        var fx = m.pointee.fx
        let rv = m.pointee.reverb, verb = reverb, smp = sampler, syn = notes
        var rvW0 = m.pointee.rvW0, rvW1 = m.pointee.rvW1, rvWM = m.pointee.rvWM

        let oL = channels.count > 0 ? channels[0] : nil
        let oR = channels.count > 1 ? channels[1] : nil
        let hL = channels.count > 2 ? channels[2] : nil
        let hR = channels.count > 3 ? channels[3] : nil
        var pk: Float = 0, pkR: Float = 0

        for i in 0..<n {
            let t = Double(i) * inv
            let gA = gA0 + (tA - gA0) * t, gB = gB0 + (tB - gB0) * t
            let gC = gC0 + (tC - gC0) * t, gD = gD0 + (tD - gD0) * t, gM = gM0 + (tM - gM0) * t
            var al = Double(d0.outL[i]), ar = Double(d0.outR[i])
            var bl = Double(d1.outL[i]), br = Double(d1.outR[i])
            var cl3 = Double(d2.outL[i]), cr3 = Double(d2.outR[i])
            var dl4 = Double(d3.outL[i]), dr4 = Double(d3.outR[i])
            // `routed` is the switch position (0, 1, 2); `route` the deck it means now
            let fxRun = fx.step(on: fxOn, target: route, freqT: fxFreq, resoT: fxReso, mode: fxMode)
            if fxRun {
                switch fx.routed {
                case 0: fx.process(&al, &ar, sr: sr)
                case 1: fx.process(&bl, &br, sr: sr)
                case 2: fx.process(&cl3, &cr3, sr: sr)
                case 3: fx.process(&dl4, &dr4, sr: sr)
                default: break
                }
            }
            let pads = smp.tick() + syn.tick()          // SAMPLER pads (drums right, notes left) play into the master
            var sl = al * gA + bl * gB + cl3 * gC + dl4 * gD + pads
            var sr2 = ar * gA + br * gB + cr3 * gC + dr4 * gD + pads
            // send reverb, fed from what the 1 / 2 / MASTER switch picks (glides when switched, no click);
            // it returns into the mix before the master filter, so the filter takes the tails too
            rvW0 += ((fxTarget == 0 ? 1 : 0) - rvW0) * 0.002
            rvW1 += ((fxTarget == 1 ? 1 : 0) - rvW1) * 0.002
            rvWM += ((fxTarget == 2 ? 1 : 0) - rvWM) * 0.002
            let lL = sideL == 0 ? al * gA : cl3 * gC, lR = sideL == 0 ? ar * gA : cr3 * gC
            let rL = sideR == 1 ? bl * gB : dl4 * gD, rR = sideR == 1 ? br * gB : dr4 * gD
            let inL = lL * rvW0 + rL * rvW1 + sl * rvWM
            let inR = lR * rvW0 + rR * rvW1 + sr2 * rvWM
            let (wl, wr) = verb.process(inL, inR, rv)
            sl += wl; sr2 += wr
            if fxRun && fx.routed == 4 { fx.process(&sl, &sr2, sr: sr) }
            var ml = sl * gM
            var mr = sr2 * gM
            ml = max(-1, min(1, ml)); mr = max(-1, min(1, mr))
            let fl = Float(ml), fr = Float(mr)
            oL?[offset + i] = fl
            oR?[offset + i] = fr
            pk = max(pk, abs(fl)); pkR = max(pkR, abs(fr))
            if hL != nil || hR != nil {
                var cl = 0.0, cr = 0.0
                if pflA { cl += al; cr += ar }
                if pflB { cl += bl; cr += br }
                if pflC { cl += cl3; cr += cr3 }
                if pflD { cl += dl4; cr += dr4 }
                let hl = ((cl * (1 - mix)) + ml * mix) * hp
                let hr = ((cr * (1 - mix)) + mr * mix) * hp
                hL?[offset + i] = Float(max(-1, min(1, hl)))
                hR?[offset + i] = Float(max(-1, min(1, hr)))
            }
        }
        m.pointee.gA = tA; m.pointee.gB = tB; m.pointee.gC = tC; m.pointee.gD = tD; m.pointee.gM = tM
        m.pointee.fx = fx
        m.pointee.rvW0 = rvW0; m.pointee.rvW1 = rvW1; m.pointee.rvWM = rvWM
        let decay = Float(pow(0.5, Double(n) / (outRate * 0.25)))
        m.pointee.meterL = max(pk, m.pointee.meterL * decay)
        m.pointee.meterR = max(pkR, m.pointee.meterR * decay)
    }
}

// MARK: - Core Audio output

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let outputChannels: Int
}

enum AudioDevices {
    static func all() -> [AudioDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let ch = outputChannels(id)
            guard ch > 0 else { return nil }
            return AudioDevice(id: id, name: name(id), outputChannels: ch)
        }
    }

    static func defaultOutput() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    static func name(_ id: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let n = name else { return "Device \(id)" }
        return n.takeRetainedValue() as String
    }

    static func outputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func sampleRate(_ id: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var sr = Float64(0); var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &sr)
        return sr > 0 ? sr : 48_000
    }

    static func setBufferSize(_ id: AudioDeviceID, frames: UInt32) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var f = frames
        AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &f)
    }
}

/// AUHAL output unit feeding the mix engine.
final class AudioOutput {
    let engine: MixEngine
    private var unit: AudioUnit?
    private(set) var device: AudioDevice?
    private(set) var channels = 2
    private var channelPtrs: [UnsafeMutablePointer<Float>?] = [nil, nil, nil, nil]

    init(engine: MixEngine) { self.engine = engine }

    var hasHeadphoneOutput: Bool { channels >= 4 }

    func start(_ dev: AudioDevice) throws {
        stop()
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw err("No output unit") }
        var u: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &u), "new unit")
        guard let unit = u else { throw err("No output unit") }

        var id = dev.id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, UInt32(MemoryLayout<AudioDeviceID>.size)), "set device")
        AudioDevices.setBufferSize(dev.id, frames: 256)
        let sr = AudioDevices.sampleRate(dev.id)
        channels = min(4, max(2, dev.outputChannels))
        var fmt = AudioStreamBasicDescription(
            mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "format")
        engine.setOutputRate(sr)

        var cb = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
            let me = Unmanaged<AudioOutput>.fromOpaque(refCon).takeUnretainedValue()
            guard let ioData else { return noErr }
            me.render(Int(frames), ioData)
            return noErr
        }, inputProcRefCon: Unmanaged.passRetained(self).toOpaque())   // released in stop(), after the unit is gone
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "callback")
        try check(AudioUnitInitialize(unit), "initialize")
        try check(AudioOutputUnitStart(unit), "start")
        self.unit = unit
        self.device = dev
    }

    private func render(_ n: Int, _ io: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(io)
        for c in 0..<4 {
            channelPtrs[c] = c < abl.count ? abl[c].mData?.assumingMemoryBound(to: Float.self) : nil
        }
        engine.render(n, channels: channelPtrs)
    }

    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        device = nil
        Unmanaged.passUnretained(self).release()        // the reference the render callback held
    }

    private func err(_ s: String) -> NSError { NSError(domain: "Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
    private func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw err("\(what) failed (\(status))") }
    }
}
