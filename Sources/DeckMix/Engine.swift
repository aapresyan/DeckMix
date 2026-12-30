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
    var lowG = 1.0, loMidG = 1.0, hiMidG = 1.0, highG = 1.0, trimG = 1.0
}

/// One controller's filter (BEAT FX section) and reverb send, and where its 1 / 2 / MASTER switch sends them.
struct FxParams {
    // target: 0 = ch 1, 1 = ch 2, 2 = master (two controllers: both of its own channels); mode: 0 LPF, 1 BPF, 2 HPF
    var on = false, target = 2, freq = 1.0, reso = 0.3, mode = 0
    var send = 0.0
    var verb = ReverbParams()      // the send effect and its settings
}

struct MasterParams {
    var master = 0.8, cueMix = 0.5, headphones = 0.7
    var cueMix2 = 0.0, headphones2 = 0.7        // the second controller's headphones
    /// Filter and reverb send of the first (or only) controller and of the second.
    var fxA = FxParams(), fxB = FxParams()
    /// Controller (0 / 1) whose audio device carries the master; the other one's gets the master too, and its own headphones.
    var mainUnit = 0
    /// Two controllers: the first's effects act on decks 1 / 2 only, the second's on 3 / 4 only.
    var split = false
    /// Decks the controller's left and right side play (4-deck mode: 0 or 2, 1 or 3); the 1 / 2 switch means these.
    var sideL = 0, sideR = 1
    /// Deck each jog wheel turns: controller 1 left / right, controller 2 left / right (read on the MIDI thread).
    var jogDecks = (0, 1, 2, 3)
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
        let loMidT = EQCurve.midGain(p.pointee.eqLoMid)
        let hiMidT = EQCurve.midGain(p.pointee.eqHiMid)

        let loopOn = p.pointee.loopActive
        let ls = p.pointee.loopStart, le = p.pointee.loopEnd
        let loopLen = le - ls

        var pos = s.pointee.pos, rate = s.pointee.rate, gate = s.pointee.gate
        var lowG = s.pointee.lowG, highG = s.pointee.highG, trimG = s.pointee.trimG
        var loMidG = s.pointee.loMidG, hiMidG = s.pointee.hiMidG
        var peakL: Float = 0, peakR: Float = 0
        let gs = 0.002

        for i in 0..<n {
            rate += (target - rate) * k
            let gateT: Double = abs(rate) > 0.002 ? 1 : 0
            gate += (gateT - gate) * 0.003
            lowG += (lowT - lowG) * gs
            highG += (highT - highG) * gs
            loMidG += (loMidT - loMidG) * gs
            hiMidG += (hiMidT - hiMidG) * gs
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

            let yl = s.pointee.eq.l.process(xl * trimG, low: lowG, loMid: loMidG, hiMid: hiMidG, high: highG)
            let yr = s.pointee.eq.r.process(xr * trimG, low: lowG, loMid: loMidG, hiMid: hiMidG, high: highG)
            let fl = Float(yl), fr = Float(yr)
            outL[i] = fl; outR[i] = fr
            peakL = max(peakL, abs(fl)); peakR = max(peakR, abs(fr))
        }

        s.pointee.pos = pos; s.pointee.rate = rate; s.pointee.gate = gate
        s.pointee.lowG = lowG; s.pointee.highG = highG; s.pointee.trimG = trimG
        s.pointee.loMidG = loMidG; s.pointee.hiMidG = hiMidG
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
    /// Send effects: the first (or only) controller's, and the second's.
    let sendA: SendFX, sendB: SendFX
    /// Audio thread only: a filter for each deck and one for the master, and the reverb send each has now.
    private let filters = UnsafeMutablePointer<XoneFilter>.allocate(capacity: 5)
    private let sends = UnsafeMutablePointer<Double>.allocate(capacity: 5)
    let sampler: Sampler
    let recorder = Recorder()
    let notes: NoteSynth

    init(outRate: Double = 48_000) {
        self.outRate = outRate
        decks = (0..<4).map { _ in DeckDSP(outRate: outRate) }   // decks 3 and 4 are silent in 2-deck mode
        sendA = SendFX(sampleRate: outRate)
        sendB = SendFX(sampleRate: outRate)
        sampler = Sampler(sampleRate: outRate)
        notes = NoteSynth(sampleRate: outRate)
        master.initialize(to: MasterParams())
        filters.initialize(repeating: XoneFilter(), count: 5)
        sends.initialize(repeating: 0, count: 5)
    }

    /// Called (main thread) before the sample rate changes: a recording can't go on in the same file.
    var onRateChange: (() -> Void)?

    func setOutputRate(_ sr: Double) {
        if sr != outRate { onRateChange?() }
        outRate = sr
        decks.forEach { $0.setOutputRate(sr) }
        sendA.setSampleRate(sr)
        sendB.setSampleRate(sr)
        sampler.setSampleRate(sr)
        notes.setSampleRate(sr)
    }

    /// Fills up to 8 channels: 1/2 master, 3/4 headphones (DDJ-400 layout), and with a second controller's
    /// audio device 5/6 the master again and 7/8 its headphones.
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
        // each controller's headphones have their own CUE MIX and PHONES (one controller: the first's)
        let mainSecond = m.pointee.split && m.pointee.mainUnit == 1, otherSecond = m.pointee.split && m.pointee.mainUnit == 0
        let mix = mainSecond ? m.pointee.cueMix2 : m.pointee.cueMix, hp = mainSecond ? m.pointee.headphones2 : m.pointee.headphones
        let xMix = otherSecond ? m.pointee.cueMix2 : m.pointee.cueMix, xHp = otherSecond ? m.pointee.headphones2 : m.pointee.headphones
        let inv = 1 / Double(n)
        let sr = outRate, fxs = filters, snd = sends
        // which controller's effects act on each deck (nil: none now), and on the master
        let fA = m.pointee.fxA, fB = m.pointee.fxB, split = m.pointee.split
        let sideL = m.pointee.sideL, sideR = m.pointee.sideR
        func takes(_ d: Int) -> Bool {
            if split { let t = d < 2 ? fA.target : fB.target; return t == 2 || t == d % 2 }
            return (fA.target == 0 && d == sideL) || (fA.target == 1 && d == sideR)
        }
        let in0 = takes(0), in1 = takes(1), in2 = takes(2), in3 = takes(3), inM = !split && fA.target == 2
        let fR = split ? fB : fA                     // decks 3 / 4: the second controller's settings
        var vA = fA.verb, vB = fB.verb
        vA.send = fA.send; vB.send = split ? fB.send : 0
        let rec = recorder, recording = recorder.isOn
        let xA = sendA, xB = sendB, smp = sampler, syn = notes

        let oL = channels.count > 0 ? channels[0] : nil
        let oR = channels.count > 1 ? channels[1] : nil
        let hL = channels.count > 2 ? channels[2] : nil
        let hR = channels.count > 3 ? channels[3] : nil
        let xL = channels.count > 6 ? channels[6] : nil
        let xR = channels.count > 7 ? channels[7] : nil
        // the second controller gets the master too: its MASTER CUE button takes it from there, inside the device
        let yL = channels.count > 4 ? channels[4] : nil
        let yR = channels.count > 5 ? channels[5] : nil
        // two controllers: each one's headphones hear the CUEs of its own decks only
        let own = split && xL != nil, mainFirst = m.pointee.mainUnit == 0
        var pk: Float = 0, pkR: Float = 0

        for i in 0..<n {
            let t = Double(i) * inv
            let gA = gA0 + (tA - gA0) * t, gB = gB0 + (tB - gB0) * t
            let gC = gC0 + (tC - gC0) * t, gD = gD0 + (tD - gD0) * t, gM = gM0 + (tM - gM0) * t
            var al = Double(d0.outL[i]), ar = Double(d0.outR[i])
            var bl = Double(d1.outL[i]), br = Double(d1.outR[i])
            var cl3 = Double(d2.outL[i]), cr3 = Double(d2.outR[i])
            var dl4 = Double(d3.outL[i]), dr4 = Double(d3.outR[i])
            // each deck has its own filter, set by the controller that plays it
            if fxs[0].step(on: fA.on && in0, target: 0, freqT: fA.freq, resoT: fA.reso, mode: fA.mode) { fxs[0].process(&al, &ar, sr: sr) }
            if fxs[1].step(on: fA.on && in1, target: 0, freqT: fA.freq, resoT: fA.reso, mode: fA.mode) { fxs[1].process(&bl, &br, sr: sr) }
            if fxs[2].step(on: fR.on && in2, target: 0, freqT: fR.freq, resoT: fR.reso, mode: fR.mode) { fxs[2].process(&cl3, &cr3, sr: sr) }
            if fxs[3].step(on: fR.on && in3, target: 0, freqT: fR.freq, resoT: fR.reso, mode: fR.mode) { fxs[3].process(&dl4, &dr4, sr: sr) }
            let pads = smp.tick() + syn.tick()          // SAMPLER pads (drums right, notes left) play into the master
            var sl = al * gA + bl * gB + cl3 * gC + dl4 * gD + pads
            var sr2 = ar * gA + br * gB + cr3 * gC + dr4 * gD + pads
            // send reverb, fed from what each controller's switch picks (glides when switched, no click);
            // it returns into the mix before the master filter, so the filter takes the tails too
            snd[0] += ((in0 ? fA.send : 0) - snd[0]) * 0.002
            snd[1] += ((in1 ? fA.send : 0) - snd[1]) * 0.002
            snd[2] += ((in2 ? fR.send : 0) - snd[2]) * 0.002
            snd[3] += ((in3 ? fR.send : 0) - snd[3]) * 0.002
            snd[4] += ((inM ? fA.send : 0) - snd[4]) * 0.002
            let s0 = snd[0] * snd[0] * gA, s1 = snd[1] * snd[1] * gB, s2 = snd[2] * snd[2] * gC, s3 = snd[3] * snd[3] * gD
            let s4 = snd[4] * snd[4]
            // decks 3 / 4 feed the second controller's effect, or with one controller the same as 1 / 2
            let r2 = cl3 * s2 + dl4 * s3, r3 = cr3 * s2 + dr4 * s3
            let (wl1, wr1) = xA.process(al * s0 + bl * s1 + (split ? 0 : r2) + sl * s4, ar * s0 + br * s1 + (split ? 0 : r3) + sr2 * s4, vA)
            let (wl2, wr2) = xB.process(split ? r2 : 0, split ? r3 : 0, vB)
            let wl = wl1 + wl2, wr = wr1 + wr2
            sl += wl; sr2 += wr
            if fxs[4].step(on: fA.on && inM, target: 0, freqT: fA.freq, resoT: fA.reso, mode: fA.mode) { fxs[4].process(&sl, &sr2, sr: sr) }
            // the recording is taken before the MASTER knob (at its normal 80 %), so turning that down for the room
            // doesn't make the recording quiet; peaks are rounded off instead of clipped
            if recording { rec.push(XoneFilter.soft(sl * 0.8), XoneFilter.soft(sr2 * 0.8)) }
            var ml = sl * gM
            var mr = sr2 * gM
            ml = max(-1, min(1, ml)); mr = max(-1, min(1, mr))
            let fl = Float(ml), fr = Float(mr)
            oL?[offset + i] = fl
            oR?[offset + i] = fr
            yL?[offset + i] = fl
            yR?[offset + i] = fr
            pk = max(pk, abs(fl)); pkR = max(pkR, abs(fr))
            if hL != nil || hR != nil {
                var c1 = 0.0, c1r = 0.0, c2 = 0.0, c2r = 0.0        // cued decks 1 / 2, and 3 / 4
                if pflA { c1 += al; c1r += ar }
                if pflB { c1 += bl; c1r += br }
                if pflC { c2 += cl3; c2r += cr3 }
                if pflD { c2 += dl4; c2r += dr4 }
                let cl = own ? (mainFirst ? c1 : c2) : c1 + c2
                let cr = own ? (mainFirst ? c1r : c2r) : c1r + c2r
                if let xL, let xR {
                    let ol = own ? (mainFirst ? c2 : c1) : c1 + c2
                    let or = own ? (mainFirst ? c2r : c1r) : c1r + c2r
                    xL[offset + i] = Float(max(-1, min(1, (ol * (1 - xMix) + ml * xMix) * xHp)))
                    xR[offset + i] = Float(max(-1, min(1, (or * (1 - xMix) + mr * xMix) * xHp)))
                }
                let hl = ((cl * (1 - mix)) + ml * mix) * hp
                let hr = ((cr * (1 - mix)) + mr * mix) * hp
                hL?[offset + i] = Float(max(-1, min(1, hl)))
                hR?[offset + i] = Float(max(-1, min(1, hr)))
            }
        }
        m.pointee.gA = tA; m.pointee.gB = tB; m.pointee.gC = tC; m.pointee.gD = tD; m.pointee.gM = tM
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
            guard ch > 0, uid(id) != pairUID else { return nil }
            return AudioDevice(id: id, name: name(id), outputChannels: ch)
        }
    }

    static let pairUID = "com.armen.deckmix.pair"

    /// Joins two devices into one with the channels of both, `a` first and setting the clock, so a single
    /// callback feeds both in step. Private to DeckMix and gone when it quits.
    static func makePair(_ a: AudioDevice, _ b: AudioDevice) -> AudioDeviceID? {
        let main = uid(a.id), other = uid(b.id)
        guard !main.isEmpty, !other.isEmpty, main != other else { return nil }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DeckMix controllers",
            kAudioAggregateDeviceUIDKey: pairUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceMainSubDeviceKey: main,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: main],
                [kAudioSubDeviceUIDKey: other, kAudioSubDeviceDriftCompensationKey: 1],
            ],
        ]
        var id = AudioDeviceID(0)
        guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id) == noErr, id != 0 else { return nil }
        // its channels appear a moment later
        let want = a.outputChannels + b.outputChannels
        for _ in 0..<50 {
            if outputChannels(id) >= want { return id }
            usleep(20_000)
        }
        AudioHardwareDestroyAggregateDevice(id)
        return nil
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

    /// The device's lasting identifier (its AudioDeviceID changes each time it is plugged in).
    static func uid(_ id: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &uid) == noErr, let u = uid else { return "" }
        return u.takeRetainedValue() as String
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
    /// The other controller's device, for its headphones.
    private(set) var second: AudioDevice?
    private var pair: AudioDeviceID?
    private(set) var channels = 2
    private var channelPtrs = [UnsafeMutablePointer<Float>?](repeating: nil, count: 8)

    init(engine: MixEngine) { self.engine = engine }

    var hasHeadphoneOutput: Bool { channels >= 4 }

    func start(_ dev: AudioDevice, second other: AudioDevice? = nil) throws {
        stop()
        if let other, dev.outputChannels == 4, other.outputChannels == 4 { pair = AudioDevices.makePair(dev, other) }
        do { try open(dev, pair ?? dev.id, channels: pair != nil ? 8 : min(4, max(2, dev.outputChannels))) } catch {
            guard pair != nil else { throw error }
            dropPair()                                // the two don't work together: play on the main one alone
            try open(dev, dev.id, channels: 4)
        }
        second = other                                // also when it failed, so it isn't tried again and again
    }

    private func dropPair() {
        if let p = pair { AudioHardwareDestroyAggregateDevice(p) }
        pair = nil
    }

    private func open(_ dev: AudioDevice, _ hal: AudioDeviceID, channels count: Int) throws {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw err("No output unit") }
        var u: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &u), "new unit")
        guard let unit = u else { throw err("No output unit") }

        var id = hal
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, UInt32(MemoryLayout<AudioDeviceID>.size)), "set device")
        AudioDevices.setBufferSize(hal, frames: 256)
        let sr = AudioDevices.sampleRate(hal)
        channels = count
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
        for c in 0..<8 {
            channelPtrs[c] = c < abl.count ? abl[c].mData?.assumingMemoryBound(to: Float.self) : nil
        }
        engine.render(n, channels: channelPtrs)
    }

    func stop() {
        second = nil
        guard let unit else { dropPair(); return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        device = nil
        dropPair()
        Unmanaged.passUnretained(self).release()        // the reference the render callback held
    }

    private func err(_ s: String) -> NSError { NSError(domain: "Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
    private func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw err("\(what) failed (\(status))") }
    }
}
