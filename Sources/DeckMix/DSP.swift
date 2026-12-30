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

    /// Band-pass with unity gain at its centre.
    mutating func setBandpass(_ f: Double, q: Double, sr: Double) {
        let w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * q), a0 = 1 + al
        b0 = al / a0; b1 = 0; b2 = -b0
        a1 = -2 * c / a0; a2 = (1 - al) / a0
    }

    /// All-pass (the phase two 4th-order Linkwitz-Riley halves add up to, with q = 0.7071).
    mutating func setAllpass(_ f: Double, q: Double, sr: Double) {
        let w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * q), a0 = 1 + al
        b0 = (1 - al) / a0; b1 = -2 * c / a0; b2 = 1
        a1 = b1; a2 = b0
    }
}

/// One channel of the 4-band EQ, with the Xone:96's bands and ranges.
/// LO MID (350 Hz) and HI MID (1.1 kHz) are bells: a band-pass is added to or taken from the signal, so
/// the centre of the bell is at exactly the knob's gain and its width stays the same all the way. Cuts take
/// a wide band out (a real gap, not a notch), boosts are narrower so they don't lift the bass or the top.
/// LO and HI are then split off at 180 Hz and 3 kHz with 24 dB/oct (4th-order Linkwitz-Riley) filters, so
/// a killed band is really gone; with every knob at its centre the bands sum back flat.
struct EQChannel {
    var cutLo = Biquad(), cutHi = Biquad(), boostLo = Biquad(), boostHi = Biquad()
    var lowLP1 = Biquad(), lowLP2 = Biquad(), lowHP1 = Biquad(), lowHP2 = Biquad()   // split at 180 Hz
    var hiLP1 = Biquad(), hiLP2 = Biquad(), hiHP1 = Biquad(), hiHP2 = Biquad()       // split at 3 kHz
    var align = Biquad()                        // the 3 kHz split's phase, for the LO band: keeps the sum flat

    @inline(__always) mutating func process(_ x0: Double, low: Double, loMid: Double, hiMid: Double, high: Double) -> Double {
        let l = loMid - 1, h = hiMid - 1
        let x1 = x0 + min(l, 0) * cutLo.process(x0) + max(l, 0) * boostLo.process(x0)
        let x = x1 + min(h, 0) * cutHi.process(x1) + max(h, 0) * boostHi.process(x1)
        let lo = align.process(lowLP2.process(lowLP1.process(x)))
        let rest = lowHP2.process(lowHP1.process(x))
        let mid = hiLP2.process(hiLP1.process(rest))
        let hi = hiHP2.process(hiHP1.process(rest))
        return lo * low + mid + hi * high
    }
}

struct XoneEQ {
    // Allen & Heath Xone:96 channels 1-4 (user guide): LO 180 Hz, LO MID 350 Hz, HI MID 1.1 kHz, HI 3 kHz.
    static let lowCrossover = 180.0
    static let loMidFreq = 350.0
    static let hiMidFreq = 1_100.0
    static let highCrossover = 3_000.0
    static let cutQ = 0.4, boostQ = 1.2

    var l = EQChannel(), r = EQChannel()

    mutating func setup(sampleRate sr: Double) {
        let q = 0.5.squareRoot()    // two Butterworth halves in a row = 4th-order Linkwitz-Riley
        var c = EQChannel()
        c.cutLo.setBandpass(Self.loMidFreq, q: Self.cutQ, sr: sr)
        c.cutHi.setBandpass(Self.hiMidFreq, q: Self.cutQ, sr: sr)
        c.boostLo.setBandpass(Self.loMidFreq, q: Self.boostQ, sr: sr)
        c.boostHi.setBandpass(Self.hiMidFreq, q: Self.boostQ, sr: sr)
        c.lowLP1.setLowpass(Self.lowCrossover, q: q, sr: sr); c.lowLP2 = c.lowLP1
        c.lowHP1.setHighpass(Self.lowCrossover, q: q, sr: sr); c.lowHP2 = c.lowHP1
        c.hiLP1.setLowpass(Self.highCrossover, q: q, sr: sr); c.hiLP2 = c.hiLP1
        c.hiHP1.setHighpass(Self.highCrossover, q: q, sr: sr); c.hiHP2 = c.hiHP1
        c.align.setAllpass(Self.highCrossover, q: q, sr: sr)
        l = c; r = c
    }
}

/// Knob position (0...1, centre detent 0.5 = flat) to gain. The gain follows the knob in a straight line on
/// the way down, so every part of the turn does the same amount, and all four knobs feel alike around the
/// centre. The ranges are the Xone:96's.
enum EQCurve {
    static let midBoostDb = 10.0, midCutDb = -27.0
    /// LO / HI: silent at 0, flat at centre, double (+6 dB) at full, in one straight line.
    static func killGain(_ v: Double) -> Double { 2 * min(1, max(0, v)) }
    /// LO MID / HI MID: -27 dB at 0 in a straight line to flat at centre, then evenly in dB to +10 dB.
    static func midGain(_ v: Double) -> Double {
        if v >= 0.5 { return pow(10, midBoostDb * (v - 0.5) / 0.5 / 20) }
        let floor = pow(10, midCutDb / 20)
        return floor + (1 - floor) * max(0, v) / 0.5
    }
    static func midDb(_ v: Double) -> Double { 20 * log10(midGain(v)) }
    /// GAIN: -∞ at 0, unity at centre, +10 dB at full (Xone:96 channel gain).
    static func trimGain(_ v: Double) -> Double {
        if v >= 0.5 { return pow(10, (10 * (v - 0.5) / 0.5) / 20) }
        let t = max(0, v / 0.5)
        return t * t
    }
    static func faderGain(_ v: Double) -> Double { v * v }
    static func dbText(kill v: Double) -> String {
        let g = killGain(v)
        return g < 0.001 ? "KILL" : String(format: "%+.1f dB", 20 * log10(g))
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
    var routed = -1          // 0 = running, -1 = out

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
