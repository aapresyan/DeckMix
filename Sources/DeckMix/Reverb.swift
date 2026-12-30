import Foundation

/// Reverb settings, written by the UI / MIDI, read by the audio thread.
struct ReverbParams {
    var send = 0.0                 // the highest send in use; 0 lets the reverb rest (the sends themselves are applied in the mixer)
    var mix = 0.5                  // how loud the reverb comes back
    var decay = 0.5, predelay = 0.15, low = 0.5, high = 0.5, shimmer = 0.0
    var type = 0                   // 0 plate, 1 room, 2 spring, 3 hall, 4 echo, 5 ping pong, 6 dub, 7 flanger, 8 phaser
    var mod = 1                    // 0 off, 1 light, 2 deep
    var time = 0.65                // echo / sweep time knob (see BeatTimes)
    var beat = 0.5                 // seconds per beat of the track it follows
}

// MARK: - building blocks

/// Power-of-two delay line with integer and interpolated taps.
struct DelayLine {
    let buf: UnsafeMutablePointer<Float>
    let mask: Int
    var w = 0
    init(maxSamples: Int) {
        var n = 1
        while n < maxSamples + 4 { n <<= 1 }
        buf = .allocate(capacity: n)
        buf.initialize(repeating: 0, count: n)
        mask = n - 1
    }
    func free() { buf.deallocate() }
    mutating func clear() { buf.update(repeating: 0, count: mask + 1); w = 0 }
    @inline(__always) mutating func write(_ x: Double) { buf[w] = Float(x); w = (w + 1) & mask }
    /// Sample written `d` samples ago (d >= 1).
    @inline(__always) func tap(_ d: Int) -> Double { Double(buf[(w - d) & mask]) }
    @inline(__always) func tapFrac(_ d: Double) -> Double {
        let i = Int(d), f = d - Double(i)
        let a = Double(buf[(w - i) & mask]), b = Double(buf[(w - i - 1) & mask])
        return a + (b - a) * f
    }
}

/// Schroeder all-pass diffuser on a delay line (optionally modulated).
struct Diffuser {
    var line: DelayLine
    var len: Double
    init(_ len: Double, extra: Int = 64) { line = DelayLine(maxSamples: Int(len) + extra); self.len = len }
    @inline(__always) mutating func process(_ x: Double, _ g: Double, mod: Double = 0) -> Double {
        let d = mod == 0 ? line.tap(Int(len)) : line.tapFrac(len + mod)
        let v = x - g * d
        line.write(v)
        return d + g * v
    }
}

/// One-pole low-pass.
struct OnePole {
    var z = 0.0
    @inline(__always) mutating func lp(_ x: Double, _ a: Double) -> Double { z += (x - z) * a; return z }
}

/// RBJ shelf used for the LOW and HIGH tone of the reverb.
struct Shelf {
    var bq = Biquad()
    mutating func set(low: Bool, f: Double, db: Double, sr: Double) {
        let A = pow(10, db / 40), w = 2 * Double.pi * f / sr, c = cos(w), s = sin(w)
        let al = s / 2 * sqrt(2.0), sA = 2 * sqrt(A) * al
        var b0, b1, b2, a0, a1, a2: Double
        if low {
            b0 = A * ((A + 1) - (A - 1) * c + sA); b1 = 2 * A * ((A - 1) - (A + 1) * c); b2 = A * ((A + 1) - (A - 1) * c - sA)
            a0 = (A + 1) + (A - 1) * c + sA; a1 = -2 * ((A - 1) + (A + 1) * c); a2 = (A + 1) + (A - 1) * c - sA
        } else {
            b0 = A * ((A + 1) + (A - 1) * c + sA); b1 = -2 * A * ((A - 1) + (A + 1) * c); b2 = A * ((A + 1) + (A - 1) * c - sA)
            a0 = (A + 1) - (A - 1) * c + sA; a1 = 2 * ((A - 1) - (A + 1) * c); a2 = (A + 1) - (A - 1) * c - sA
        }
        bq.b0 = b0 / a0; bq.b1 = b1 / a0; bq.b2 = b2 / a0; bq.a1 = a1 / a0; bq.a2 = a2 / a0
    }
}

// MARK: - Reverb

/// A send reverb in the spirit of a modern pedal "reverberator": PLATE (a figure-eight all-pass tank,
/// dense and bright), ROOM (the same tank made small, with early reflections), HALL (made larger, longer and darker), SPRING (dispersive
/// all-pass chains in a feedback loop, the "drip" and boing). MOD wobbles the tank (off / light / deep),
/// SHIMMER feeds an octave-up copy of the tail back in, so it keeps climbing. LOW / HIGH shape the tail
/// (in the loop, so they change how long lows and highs ring) and DECAY sets its length.
/// Audio thread only, except `setSampleRate` (called while the audio is stopped).
final class Reverb {
    private var sr = 48_000.0
    private var k = 1.0                         // sample-length scale from the 29.761 kHz reference

    // input
    private var pre = DelayLine(maxSamples: 1)
    private var inDiff: [Diffuser] = []
    private var inLP = OnePole(), inHP = OnePole()
    // plate / room tank
    private var apL = Diffuser(1), apR = Diffuser(1), ap2L = Diffuser(1), ap2R = Diffuser(1)
    private var d1L = DelayLine(maxSamples: 1), d2L = DelayLine(maxSamples: 1)
    private var d1R = DelayLine(maxSamples: 1), d2R = DelayLine(maxSamples: 1)
    private var dampL = OnePole(), dampR = OnePole(), lowL = OnePole(), lowR = OnePole()
    private var fbL = 0.0, fbR = 0.0
    private var len = [Double](repeating: 0, count: 8)
    // spring
    private var springD = [DelayLine]()
    private let springAP = UnsafeMutablePointer<Double>.allocate(capacity: 24)    // all-pass outputs, 12 per spring
    private let springAPz = UnsafeMutablePointer<Double>.allocate(capacity: 24)   // all-pass inputs
    private var springLP = [OnePole(), OnePole()], springHP = [OnePole(), OnePole()]
    private var springFb = [0.0, 0.0]
    private static let gIn: (Double, Double, Double, Double) = (0.75, 0.75, 0.625, 0.625)
    private static let early: [(Double, Double, Double)] = [(0.0043, 0.84, 0.6), (0.0071, 0.6, 0.9), (0.0117, 0.75, 0.5),
                                                            (0.0153, 0.45, 0.8), (0.0201, 0.55, 0.4), (0.0266, 0.35, 0.6)]
    // shimmer (octave up)
    private var shim = DelayLine(maxSamples: 1)
    private var shimPhase = 0.0, shimLP = OnePole(), shimOut = 0.0
    // tone
    private var loShL = Shelf(), loShR = Shelf(), hiShL = Shelf(), hiShR = Shelf()
    private var toneLow = -1.0, toneHigh = -1.0
    // smoothing / modulation
    private var lfo = 0.0, preD = 0.0, sendG = 0.0, mixG = 0.0, curType = -1
    private var allocated = false

    init(sampleRate: Double) {
        springAP.initialize(repeating: 0, count: 24); springAPz.initialize(repeating: 0, count: 24)
        setSampleRate(sampleRate)
    }
    deinit { release(); springAP.deallocate(); springAPz.deallocate() }

    private func release() {
        guard allocated else { return }
        pre.free(); inDiff.forEach { $0.line.free() }
        [apL, apR, ap2L, ap2R].forEach { $0.line.free() }
        [d1L, d2L, d1R, d2R, shim].forEach { $0.free() }
        springD.forEach { $0.free() }
        allocated = false
    }

    func setSampleRate(_ rate: Double) {
        release()
        sr = rate
        k = rate / 29_761
        pre = DelayLine(maxSamples: Int(0.5 * rate) + 8)
        inDiff = [Diffuser(142 * k), Diffuser(107 * k), Diffuser(379 * k), Diffuser(277 * k)]
        // room for the largest tank (the hall); plate and room use part of it
        let s = [672.0, 908, 4453, 3720, 4217, 3163, 1800, 2656].map { $0 * Self.hallSize }
        apL = Diffuser(s[0] * k, extra: Int(40 * k) + 64); apR = Diffuser(s[1] * k, extra: Int(40 * k) + 64)
        d1L = DelayLine(maxSamples: Int(s[2] * k)); d2L = DelayLine(maxSamples: Int(s[3] * k))
        d1R = DelayLine(maxSamples: Int(s[4] * k)); d2R = DelayLine(maxSamples: Int(s[5] * k))
        ap2L = Diffuser(s[6] * k); ap2R = Diffuser(s[7] * k)
        springD = [DelayLine(maxSamples: Int(0.06 * rate)), DelayLine(maxSamples: Int(0.06 * rate))]
        springAP.update(repeating: 0, count: 24); springAPz.update(repeating: 0, count: 24)
        shim = DelayLine(maxSamples: 8192)
        allocated = true
        curType = -1
        toneLow = -1; toneHigh = -1
    }

    private static let hallSize = 1.6
    /// Lengths for the current type (plate full size, room about 40 %, hall 160 %).
    private func setType(_ t: Int) {
        let scale = t == 1 ? 0.42 : t == 3 ? Self.hallSize : 1.0
        let s: [Double] = [672, 908, 4453, 3720, 4217, 3163, 1800, 2656]
        for i in 0..<8 { len[i] = s[i] * k * scale }
        apL.len = len[0]; apR.len = len[1]; ap2L.len = len[6]; ap2R.len = len[7]
        // start empty: at another size the old contents would come out as clicks (the caller has faded us out)
        d1L.clear(); d2L.clear(); d1R.clear(); d2R.clear()
        apL.line.clear(); apR.line.clear(); ap2L.line.clear(); ap2R.line.clear()
        fbL = 0; fbR = 0
        curType = t
    }

    /// One stereo sample of the mix in, the wet return out (already at the MIX level).
    @inline(__always) func process(_ inL: Double, _ inR: Double, _ p: ReverbParams) -> (Double, Double) {
        if curType != p.type { setType(p.type) }
        sendG += (p.send - sendG) * 0.002
        mixG += (p.mix - mixG) * 0.002
        if sendG < 0.0001 && abs(fbL) + abs(fbR) + abs(springFb[0]) + abs(springFb[1]) < 1e-6 && shimOut == 0 {
            return (0, 0)                                          // nothing going in and the tail has died
        }
        // pre-delay (glides when turned, so it doesn't click)
        let preT = max(1, p.predelay * 0.5 * sr)
        preD += (preT - preD) * 0.0005
        let x = (inL + inR) * 0.5
        pre.write(x)
        var v = pre.tapFrac(preD)
        // brick-wall-free input band: a little low cut and high cut so the tail stays clean
        v -= inHP.lp(v, 0.004)
        v = inLP.lp(v, 0.75)
        v += shimOut * min(0.55, p.shimmer * 0.6)              // shimmer feeds the octave back in

        // LFO for MOD
        lfo += 2 * Double.pi * (p.mod == 2 ? 0.9 : 0.55) / sr
        if lfo > 2 * Double.pi { lfo -= 2 * Double.pi }
        let depth = (p.mod == 0 ? 0 : p.mod == 1 ? 6.0 : 22.0) * k
        let mL = depth * (1 + sin(lfo)), mR = depth * (1 + cos(lfo))

        // tone: HIGH sets the damping in the loop (2.5 – 16 kHz), LOW the bass decay
        let dampA = 1 - exp(-2 * Double.pi * ((p.type == 3 ? 1_700 : 2_500) * pow(6.4, p.high)) / sr)
        let lowMul = 1 + (p.low - 0.5) * 0.6                   // 0.7 … 1.3 per pass on the lows
        let lowA = 1 - exp(-2 * Double.pi * 300 / sr)
        if abs(p.low - toneLow) > 0.002 || abs(p.high - toneHigh) > 0.002 {
            toneLow = p.low; toneHigh = p.high
            loShL.set(low: true, f: 220, db: (p.low - 0.5) * 18, sr: sr); loShR.bq = loShL.bq
            hiShL.set(low: false, f: 3_500, db: (p.high - 0.5) * 18, sr: sr); hiShR.bq = hiShL.bq
        }

        var outL = 0.0, outR = 0.0
        if p.type == 2 {
            (outL, outR) = spring(v, p, lowMul: lowMul, lowA: lowA, dampA: dampA, mod: mL)
        } else {
            (outL, outR) = tank(v, p, lowMul: lowMul, lowA: lowA, dampA: dampA, mL: mL, mR: mR)
        }

        // shimmer: octave-up pitch shift of the tail (two crossfading read heads)
        if p.shimmer > 0.001 || shimOut != 0 {
            shim.write((outL + outR) * 0.5)
            let W = 2048.0
            shimPhase += 1 / W                                  // read heads move at 2x
            if shimPhase >= 1 { shimPhase -= 1 }
            let pa = shimPhase, pb = (shimPhase + 0.5).truncatingRemainder(dividingBy: 1)
            let ga = sin(Double.pi * pa), gb = sin(Double.pi * pb)
            let ya = shim.tapFrac(W * (1 - pa) + 2), yb = shim.tapFrac(W * (1 - pb) + 2)
            shimOut = shimLP.lp(ya * ga * ga + yb * gb * gb, 0.35)
            if p.shimmer <= 0.001 && abs(shimOut) < 1e-7 { shimOut = 0 }
        }

        outL = hiShL.bq.process(loShL.bq.process(outL))
        outR = hiShR.bq.process(loShR.bq.process(outR))
        let g = mixG * 1.4
        return (XoneFilter.soft(outL * g), XoneFilter.soft(outR * g))
    }

    // Figure-eight tank (plate, and room at a smaller size with early reflections).
    @inline(__always) private func tank(_ x: Double, _ p: ReverbParams, lowMul: Double, lowA: Double, dampA: Double,
                                        mL: Double, mR: Double) -> (Double, Double) {
        let room = p.type == 1
        var v = x
        v = inDiff[0].process(v, Self.gIn.0); v = inDiff[1].process(v, Self.gIn.1)
        v = inDiff[2].process(v, Self.gIn.2); v = inDiff[3].process(v, Self.gIn.3)
        // decay → loop gain (plate rings longer than the room)
        let (gMin, gMax) = room ? (0.25, 0.9) : p.type == 3 ? (0.5, 0.95) : (0.3, 0.965)
        let gD = gMin + (gMax - gMin) * pow(p.decay, 0.7)
        let lowCap = 0.975 / gD

        // left half
        var a = v + fbR * gD
        a = apL.process(a, -0.7, mod: mL)
        d1L.write(a)
        var b = d1L.tap(Int(len[2]))
        b = dampL.lp(b, dampA)
        let lo = lowL.lp(b, lowA); b += lo * (min(lowMul, lowCap) - 1)
        b = ap2L.process(b * gD, 0.5)
        d2L.write(b)
        fbL = XoneFilter.soft(d2L.tap(Int(len[3])))
        // right half
        var c = v + fbL * gD
        c = apR.process(c, -0.7, mod: mR)
        d1R.write(c)
        var d = d1R.tap(Int(len[4]))
        d = dampR.lp(d, dampA)
        let lo2 = lowR.lp(d, lowA); d += lo2 * (min(lowMul, lowCap) - 1)
        d = ap2R.process(d * gD, 0.5)
        d2R.write(d)
        fbR = XoneFilter.soft(d2R.tap(Int(len[5])))

        // output taps (Dattorro), scaled with the tank
        let sc = room ? 0.42 : p.type == 3 ? Self.hallSize : 1.0
        func t(_ n: Double) -> Int { max(1, Int(n * k * sc)) }
        var yl = d1R.tap(t(266)) + d1R.tap(t(2974)) - ap2R.line.tap(t(1913)) + d2R.tap(t(1996))
            - d1L.tap(t(1990)) - ap2L.line.tap(t(187)) - d2L.tap(t(1066))
        var yr = d1L.tap(t(353)) + d1L.tap(t(3627)) - ap2L.line.tap(t(1228)) + d2L.tap(t(2673))
            - d1R.tap(t(2111)) - ap2R.line.tap(t(335)) - d2R.tap(t(121))
        if room {
            // early reflections from the pre-delayed input
            for (sec, gl, gr) in Self.early {
                let e = pre.tapFrac(preD + sec * sr)
                yl += e * gl * 0.5; yr += e * gr * 0.5
            }
            return (yl * 0.75, yr * 0.75)
        }
        return (yl * 0.6, yr * 0.6)
    }

    // Two springs: a delay with a chain of first-order all-passes (dispersion: highs arrive first,
    // the chirp), band-limited and fed back; a little modulation makes them wobble.
    @inline(__always) private func spring(_ x: Double, _ p: ReverbParams, lowMul: Double, lowA: Double, dampA: Double,
                                          mod: Double) -> (Double, Double) {
        let g = 0.45 + 0.5 * pow(p.decay, 0.6)                  // 0.45 … 0.95
        var o0 = 0.0, o1 = 0.0
        for s in 0..<2 {
            var v = x + springFb[s] * g
            // dispersion
            let ap = springAP + s * 12, apz = springAPz + s * 12
            for i in 0..<12 {
                let a = 0.62
                let y = -a * v + apz[i] + a * ap[i]
                apz[i] = v
                ap[i] = y
                v = y
            }
            springD[s].write(v)
            let len = (s == 0 ? 0.0331 : 0.0417) * sr
            var y = springD[s].tapFrac(len + mod * 0.25 * Double(s + 1))
            y = springLP[s].lp(y, min(dampA, 1 - exp(-2 * Double.pi * 4_800 / sr)))
            y -= springHP[s].lp(y, 1 - exp(-2 * Double.pi * 110 / sr))
            springFb[s] = XoneFilter.soft(y)
            if s == 0 { o0 = y } else { o1 = y }
        }
        return (o0 * 0.9 + o1 * 0.3, o1 * 0.9 + o0 * 0.3)
    }
}
