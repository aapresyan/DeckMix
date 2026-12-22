import Foundation

/// RBJ biquad, transposed direct form II.
struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = 0.0, z2 = 0.0

    @inline(__always) mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    mutating func setLowpass(_ f: Double, q: Double, sr: Double) {
        let w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * q), a0 = 1 + al
        b0 = (1 - c) / 2 / a0; b1 = (1 - c) / a0; b2 = b0
        a1 = -2 * c / a0; a2 = (1 - al) / a0
    }

    mutating func setHighpass(_ f: Double, q: Double, sr: Double) {
        let w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * q), a0 = 1 + al
        b0 = (1 + c) / 2 / a0; b1 = -(1 + c) / a0; b2 = b0
        a1 = -2 * c / a0; a2 = (1 - al) / a0
    }

    mutating func setPeaking(_ f: Double, q: Double, db: Double, sr: Double) {
        let A = pow(10, db / 40), w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * q)
        let a0 = 1 + al / A
        b0 = (1 + al * A) / a0; b1 = -2 * c / a0; b2 = (1 - al * A) / a0
        a1 = -2 * c / a0; a2 = (1 - al / A) / a0
    }
}

/// One channel of the Xone:96-style 4-band EQ.
/// LO and HI are 12 dB/oct (2nd-order Linkwitz-Riley) band splits at 180 Hz and 3 kHz, so they can be
/// killed completely, like the Xone's full-kill outer bands; the bands sum back flat at the centre detent.
/// LO MID (350 Hz) and HI MID (1.1 kHz) are wide bells in the middle band, -27 dB to +10 dB.
struct EQChannel {
    var lowLP = Biquad(), lowHP = Biquad()      // split at 180 Hz
    var hiLP = Biquad(), hiHP = Biquad()        // split at 3 kHz
    var apLP = Biquad(), apHP = Biquad()        // 3 kHz all-pass on the LO band, keeps the sum flat
    var bellLo = Biquad(), bellHi = Biquad()

    @inline(__always) mutating func process(_ x: Double, low: Double, high: Double) -> Double {
        let lo = lowLP.process(x)
        let rest = -lowHP.process(x)
        let hi = -hiHP.process(rest)
        var mid = hiLP.process(rest)
        mid = bellHi.process(bellLo.process(mid))
        let loAligned = apLP.process(lo) - apHP.process(lo)
        return loAligned * low + mid + hi * high
    }
}

struct XoneEQ {
    // Allen & Heath Xone:96 channels 1-4 (user guide): LO 180 Hz, LO MID 350 Hz, HI MID 1.1 kHz, HI 3 kHz.
    static let lowCrossover = 180.0
    static let loMidFreq = 350.0
    static let hiMidFreq = 1_100.0
    static let highCrossover = 3_000.0
    static let bellQ = 0.8

    var l = EQChannel(), r = EQChannel()
    var loMidDb = 0.0, hiMidDb = 0.0
    var sr = 48_000.0

    mutating func setup(sampleRate: Double) {
        sr = sampleRate
        let q = 0.5    // critically damped: LP + (-HP) = all-pass (LR2)
        var c = EQChannel()
        c.lowLP.setLowpass(Self.lowCrossover, q: q, sr: sr)
        c.lowHP.setHighpass(Self.lowCrossover, q: q, sr: sr)
        c.hiLP.setLowpass(Self.highCrossover, q: q, sr: sr)
        c.hiHP.setHighpass(Self.highCrossover, q: q, sr: sr)
        c.apLP = c.hiLP; c.apHP = c.hiHP
        c.bellLo.setPeaking(Self.loMidFreq, q: Self.bellQ, db: 0, sr: sr)
        c.bellHi.setPeaking(Self.hiMidFreq, q: Self.bellQ, db: 0, sr: sr)
        l = c; r = c
        loMidDb = 0; hiMidDb = 0
    }

    /// Recomputes bell coefficients (keeps filter state, so no clicks).
    mutating func setMids(loDb: Double, hiDb: Double) {
        if abs(loDb - loMidDb) > 0.02 {
            loMidDb = loDb
            l.bellLo.setPeaking(Self.loMidFreq, q: Self.bellQ, db: loDb, sr: sr)
            r.bellLo.b0 = l.bellLo.b0; r.bellLo.b1 = l.bellLo.b1; r.bellLo.b2 = l.bellLo.b2
            r.bellLo.a1 = l.bellLo.a1; r.bellLo.a2 = l.bellLo.a2
        }
        if abs(hiDb - hiMidDb) > 0.02 {
            hiMidDb = hiDb
            l.bellHi.setPeaking(Self.hiMidFreq, q: Self.bellQ, db: hiDb, sr: sr)
            r.bellHi.b0 = l.bellHi.b0; r.bellHi.b1 = l.bellHi.b1; r.bellHi.b2 = l.bellHi.b2
            r.bellHi.a1 = l.bellHi.a1; r.bellHi.a2 = l.bellHi.a2
        }
    }
}

/// Knob position (0...1, centre detent 0.5 = flat) to gain, following the Xone:96's asymmetric EQ.
enum EQCurve {
    static let killBoostDb = 6.0, midBoostDb = 10.0, midCutDb = -27.0
    /// LO / HI: full kill at 0, flat at centre, +6 dB at full. The cut side is even in dB down to
    /// -30 dB, and the last few degrees fade out to silence (the "kill").
    static func killGain(_ v: Double) -> Double {
        if v >= 0.5 { return pow(10, (killBoostDb * (v - 0.5) / 0.5) / 20) }
        let t = max(0, v / 0.5)            // 1 at centre, 0 fully left
        let edge = 0.08
        if t >= edge { return pow(10, (-30 * (1 - t) / (1 - edge)) / 20) }
        return pow(10, -30.0 / 20) * (t / edge)
    }
    /// LO MID / HI MID: -27 dB at 0, flat at centre, +10 dB at full.
    static func midDb(_ v: Double) -> Double {
        v >= 0.5 ? midBoostDb * (v - 0.5) / 0.5 : midCutDb * (1 - v / 0.5)
    }
    /// GAIN: -∞ at 0, unity at centre, +10 dB at full (Xone:96 channel gain).
    static func trimGain(_ v: Double) -> Double {
        if v >= 0.5 { return pow(10, (10 * (v - 0.5) / 0.5) / 20) }
        let t = max(0, v / 0.5)
        return t * t
    }
    static func faderGain(_ v: Double) -> Double { v * v }
    static func dbText(kill v: Double) -> String {
        let g = killGain(v)
        return g == 0 ? "KILL" : String(format: "%+.1f dB", 20 * log10(g))
    }
}

// MARK: - Xone-style filter

/// One channel of a resonant 2-pole (12 dB/oct) state-variable filter (topology-preserving
/// transform, so the cutoff can sweep fast without zipper noise or blowing up). It gives the
/// low-pass, band-pass and high-pass outputs at once, like the Xone VCF.
struct SVFChannel {
    var ic1 = 0.0, ic2 = 0.0
    @inline(__always) mutating func tick(_ v0: Double, a1: Double, a2: Double, a3: Double, k: Double)
        -> (lp: Double, bp: Double, hp: Double) {
        let v3 = v0 - ic2
        let v1 = a1 * ic1 + a2 * v3
        let v2 = ic2 + a2 * ic1 + a3 * v3
        ic1 = 2 * v1 - ic1
        ic2 = 2 * v2 - ic2
        return (v2, k * v1, v0 - k * v1 - v2)    // band-pass scaled to unity peak
    }
}

/// The Xone:96-style filter on the BEAT FX section: one FREQ knob (LEVEL/DEPTH) sweeps the cutoff
/// 20 Hz – 20 kHz, RESO sets the peak, LPF / BPF / HPF chooses the output, and it sits on channel 1,
/// channel 2 or the master. Everything is smoothed per sample so sweeping, switching mode, turning
/// it on or moving it to another channel never clicks.
struct XoneFilter {
    var l = SVFChannel(), r = SVFChannel()
    var freq = 0.5, reso = 0.3
    var wLP = 1.0, wBP = 0.0, wHP = 0.0
    var wet = 0.0
    var routed = -1          // where it is running now (deck 0-3, 4 = master), -1 = nowhere

    /// Called once per sample with the targets; returns false while the filter is fully out.
    @inline(__always) mutating func step(on: Bool, target: Int, freqT: Double, resoT: Double, mode: Int) -> Bool {
        let want = on ? target : -1
        if routed != want {
            wet -= 0.0025                                   // fade out (~8 ms), then move
            if wet <= 0 { wet = 0; routed = want; l = SVFChannel(); r = SVFChannel() }
        } else if routed >= 0 {
            wet = min(1, wet + 0.0025)
        }
        freq += (freqT - freq) * 0.0015
        reso += (resoT - reso) * 0.0015
        wLP += ((mode == 0 ? 1 : 0) - wLP) * 0.003
        wBP += ((mode == 1 ? 1 : 0) - wBP) * 0.003
        wHP += ((mode == 2 ? 1 : 0) - wHP) * 0.003
        return routed >= 0 && wet > 0
    }

    /// Filters one stereo sample (call only when `step` returned true).
    @inline(__always) mutating func process(_ xl: inout Double, _ xr: inout Double, sr: Double) {
        let fc = min(20 * pow(1000, freq), sr * 0.45)
        let g = tan(Double.pi * fc / sr)
        let q = 0.5 * pow(24, reso)                     // 0.5 (no peak) … 12 (singing)
        let k = 1 / q
        let a1 = 1 / (1 + g * (g + k)), a2 = g * a1, a3 = g * a2
        let ol = l.tick(xl, a1: a1, a2: a2, a3: a3, k: k)
        let orr = r.tick(xr, a1: a1, a2: a2, a3: a3, k: k)
        let yl = XoneFilter.soft(ol.lp * wLP + ol.bp * wBP + ol.hp * wHP)
        let yr = XoneFilter.soft(orr.lp * wLP + orr.bp * wBP + orr.hp * wHP)
        // At the open end of the knob (LPF fully right, HPF fully left) the sound is the dry signal,
        // at the same level as with the filter off.
        let openLP = min(1, max(0, (freq - 0.96) / 0.035))
        let openHP = min(1, max(0, (0.04 - freq) / 0.035))
        let mix = wet * (1 - wLP * openLP - wHP * openHP)
        xl += (yl - xl) * mix
        xr += (yr - xr) * mix
    }

    /// Gentle analogue-style limit for resonant peaks: clean below 0.9 (music near full level
    /// passes untouched), rounds off above.
    @inline(__always) static func soft(_ y: Double) -> Double {
        let a = abs(y)
        if a <= 0.9 { return y }
        let s = 0.9 + 0.1 * tanh((a - 0.9) / 0.1)
        return y < 0 ? -s : s
    }
}
