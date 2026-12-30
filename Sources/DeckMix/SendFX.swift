import Foundation

/// One controller's send effect: the reverbs (PLATE, ROOM, SPRING, HALL), beat-synced echoes (ECHO, PING PONG,
/// DUB) or sweeps (FLANGER, PHASER). Only the wet sound comes out; it is added to the mix. Changing the effect
/// lets the old one ring out while the new one takes the input. Audio thread only, except `setSampleRate`.
final class SendFX {
    private let reverb: Reverb
    private let echo: Echo
    private let sweep: Sweep
    private var toReverb = 0.0, toEcho = 0.0, toSweep = 0.0        // where the input goes now (glides: no clicks)
    private var lastReverb = 0, lastEcho = 4, lastSweep = 7
    private var fade = [1.0, 1.0, 1.0]                             // per family: down and up again around a change inside it

    init(sampleRate: Double) {
        reverb = Reverb(sampleRate: sampleRate)
        echo = Echo(sampleRate: sampleRate)
        sweep = Sweep(sampleRate: sampleRate)
    }

    func setSampleRate(_ sr: Double) { reverb.setSampleRate(sr); echo.setSampleRate(sr); sweep.setSampleRate(sr) }

    @inline(__always) func process(_ l: Double, _ r: Double, _ p: ReverbParams) -> (Double, Double) {
        let family = p.type <= 3 ? 0 : p.type <= 6 ? 1 : 2
        toReverb += ((family == 0 ? 1 : 0) - toReverb) * 0.002
        toEcho += ((family == 1 ? 1 : 0) - toEcho) * 0.002
        toSweep += ((family == 2 ? 1 : 0) - toSweep) * 0.002
        // another effect of the same family (PLATE → HALL) uses the same machinery: fade it out, change, fade in
        let now = family == 0 ? lastReverb : family == 1 ? lastEcho : lastSweep
        if now != p.type {
            fade[family] -= 0.003
            if fade[family] <= 0 {
                fade[family] = 0
                switch family { case 0: lastReverb = p.type; case 1: lastEcho = p.type; default: lastSweep = p.type }
            }
        }
        for i in 0..<3 where fade[i] < 1 && !(i == family && now != p.type) { fade[i] = min(1, fade[i] + 0.001) }
        var q = p
        q.type = lastReverb; q.send = family == 0 ? p.send : 0
        let a = reverb.process(l * toReverb, r * toReverb, q)
        let b = echo.process(l * toEcho, r * toEcho, p, type: lastEcho)
        let c = sweep.process(l * toSweep, r * toSweep, p, type: lastSweep)
        return (a.0 * fade[0] + b.0 * fade[1] + c.0 * fade[2], a.1 * fade[0] + b.1 * fade[1] + c.1 * fade[2])
    }
}

/// Echo times and sweep lengths, in beats, for the TIME knob.
enum BeatTimes {
    static let echo: [Double] = [1.0 / 8, 1.0 / 4, 1.0 / 3, 1.0 / 2, 3.0 / 4, 1, 2]
    static let sweep: [Double] = [1, 2, 4, 8, 16, 32]
    static func pick(_ v: Double, _ list: [Double]) -> Double { list[min(list.count - 1, max(0, Int(v * Double(list.count))))] }
    static func text(_ b: Double) -> String {
        if b >= 1 { return "\(Int(b)) BEAT\(b > 1 ? "S" : "")" }
        return abs(b - 0.75) < 0.01 ? "3/4 BEAT" : "1/\(Int((1 / b).rounded())) BEAT"
    }
}

/// ECHO: stereo repeats. PING PONG: repeats jump left and right. DUB: dark, saturated tape-style repeats.
/// DECAY = feedback, TIME = beats, LOW / HIGH = how much bass / treble survives each repeat, MOD = tape wobble.
final class Echo {
    private var sr = 48_000.0
    private var dl = DelayLine(maxSamples: 1), dr = DelayLine(maxSamples: 1)
    private var allocated = false
    private var time = 0.0, lfo = 0.0, mixG = 0.0
    private var lpL = OnePole(), lpR = OnePole(), hpL = OnePole(), hpR = OnePole()
    private var quiet = Int.max / 2                       // samples since anything was heard or fed in
    private static let maxSeconds = 2.0

    init(sampleRate: Double) { setSampleRate(sampleRate) }
    deinit { if allocated { dl.free(); dr.free() } }

    func setSampleRate(_ rate: Double) {
        if allocated { dl.free(); dr.free() }
        sr = rate
        dl = DelayLine(maxSamples: Int(rate * (Self.maxSeconds + 0.1))); dr = DelayLine(maxSamples: Int(rate * (Self.maxSeconds + 0.1)))
        allocated = true
        time = 0; quiet = Int.max / 2
    }

    @inline(__always) func process(_ l: Double, _ r: Double, _ p: ReverbParams, type: Int) -> (Double, Double) {
        if abs(l) + abs(r) > 1e-6 { quiet = 0 }
        if quiet > Int(sr * (Self.maxSeconds + 0.5)) { return (0, 0) }
        quiet += 1
        mixG += (p.mix - mixG) * 0.002
        var secs = BeatTimes.pick(p.time, BeatTimes.echo) * p.beat
        while secs > Self.maxSeconds { secs /= 2 }
        let want = max(64, secs * sr)
        if time == 0 { time = want }
        time += (want - time) * 0.0004                    // glides like a tape machine when changed
        lfo += 2 * Double.pi * 0.7 / sr
        if lfo > 2 * Double.pi { lfo -= 2 * Double.pi }
        let wow = (p.mod == 0 ? 0 : p.mod == 1 ? 0.0003 : 0.0014) * sr * (1 + sin(lfo))
        let dub = type == 6
        let fb = dub ? 0.2 + 0.77 * p.decay : 0.1 + 0.82 * p.decay
        let lpA = 1 - exp(-2 * Double.pi * (dub ? 1_200 * pow(5, p.high) : 2_500 * pow(6, p.high)) / sr)
        let hpA = 1 - exp(-2 * Double.pi * (dub ? 260 : 220) * pow(0.12, p.low) / sr)

        var yl = dl.tapFrac(time + wow), yr = dr.tapFrac(time + wow)
        yl = lpL.lp(yl, lpA); yr = lpR.lp(yr, lpA)
        yl -= hpL.lp(yl, hpA); yr -= hpR.lp(yr, hpA)
        if dub { yl = tanh(yl * 1.6) / 1.6; yr = tanh(yr * 1.6) / 1.6 }
        if type == 5 {
            dl.write((l + r) * 0.5 + yr * fb)
            dr.write(yl * max(fb, 0.55))                  // the first jump to the right is always heard
        } else {
            dl.write(XoneFilter.soft(l + yl * fb))
            dr.write(XoneFilter.soft(r + yr * fb))
        }
        if abs(yl) + abs(yr) > 1e-5 { quiet = 0 }
        let g = mixG * 1.6
        return (XoneFilter.soft(yl * g), XoneFilter.soft(yr * g))
    }
}

/// FLANGER: a short delay swept slowly, against the dry sound (the jet). PHASER: six swept all-pass stages.
/// TIME = beats for one sweep, DECAY = how sharp it is (feedback), MOD = how wide it sweeps, LOW / HIGH = tone.
final class Sweep {
    private var sr = 48_000.0
    private var dl = DelayLine(maxSamples: 1), dr = DelayLine(maxSamples: 1)
    private var allocated = false
    private var phase = 0.0, mixG = 0.0, fbL = 0.0, fbR = 0.0, width = 0.6
    private var ap = [Double](repeating: 0, count: 12)     // 6 stages, left then right
    private var loL = Shelf(), loR = Shelf(), hiL = Shelf(), hiR = Shelf()
    private var toneLow = -1.0, toneHigh = -1.0
    private var quiet = Int.max / 2

    init(sampleRate: Double) { setSampleRate(sampleRate) }
    deinit { if allocated { dl.free(); dr.free() } }

    func setSampleRate(_ rate: Double) {
        if allocated { dl.free(); dr.free() }
        sr = rate
        dl = DelayLine(maxSamples: Int(rate * 0.02)); dr = DelayLine(maxSamples: Int(rate * 0.02))
        allocated = true
        fbL = 0; fbR = 0; toneLow = -1; toneHigh = -1; quiet = Int.max / 2
        for i in 0..<12 { ap[i] = 0 }
    }

    @inline(__always) func process(_ l: Double, _ r: Double, _ p: ReverbParams, type: Int) -> (Double, Double) {
        phase += 1 / max(1, BeatTimes.pick(p.time, BeatTimes.sweep) * p.beat * sr)
        if phase >= 1 { phase -= 1 }
        if abs(l) + abs(r) > 1e-6 { quiet = 0 }
        if quiet > Int(sr) { return (0, 0) }
        quiet += 1
        mixG += (p.mix - mixG) * 0.002
        width += ((p.mod == 0 ? 0.3 : p.mod == 1 ? 0.65 : 1) - width) * 0.0005
        if abs(p.low - toneLow) > 0.002 || abs(p.high - toneHigh) > 0.002 {
            toneLow = p.low; toneHigh = p.high
            loL.set(low: true, f: 220, db: (p.low - 0.5) * 18, sr: sr); loR.bq = loL.bq
            hiL.set(low: false, f: 3_500, db: (p.high - 0.5) * 18, sr: sr); hiR.bq = hiL.bq
        }
        // 0…1 sweeps, the right side a little behind for width
        let sL = 0.5 - 0.5 * cos(2 * Double.pi * phase), sR = 0.5 - 0.5 * cos(2 * Double.pi * (phase + 0.12))
        var yl = 0.0, yr = 0.0
        if type == 7 {
            let fb = 0.15 + 0.7 * p.decay
            let span = 0.0065 * width
            dl.write(XoneFilter.soft(l + fbL * fb)); dr.write(XoneFilter.soft(r + fbR * fb))
            yl = dl.tapFrac(max(1.5, (0.0004 + span * sL * sL) * sr)); yr = dr.tapFrac(max(1.5, (0.0004 + span * sR * sR) * sr))
        } else {
            let fb = 0.75 * p.decay
            yl = stages(XoneFilter.soft(l + fbL * fb), 0, 900 * pow(6, width * (2 * sL - 1)))
            yr = stages(XoneFilter.soft(r + fbR * fb), 6, 900 * pow(6, width * (2 * sR - 1)))
        }
        fbL = yl; fbR = yr
        if abs(yl) + abs(yr) > 1e-5 { quiet = 0 }
        yl = hiL.bq.process(loL.bq.process(yl)); yr = hiR.bq.process(loR.bq.process(yr))
        let g = mixG * 2
        return (XoneFilter.soft(yl * g), XoneFilter.soft(yr * g))
    }

    @inline(__always) private func stages(_ x: Double, _ base: Int, _ f: Double) -> Double {
        let t = tan(Double.pi * min(f, sr * 0.4) / sr), a = (t - 1) / (t + 1)
        var v = x
        for i in base..<base + 6 {
            let y = a * v + ap[i]
            ap[i] = v - a * y
            v = y
        }
        return v
    }
}
