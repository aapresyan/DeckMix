import Foundation

/// SAMPLER pad mode: eight one-shot sounds in the style of a TR-909 kit, synthesized when the app
/// starts (no sample files). Pads trigger them; SHIFT + pad stops one. Plays into the master.
final class Sampler {
    static let names = ["KICK", "SNARE", "CLAP", "RIM", "CL HAT", "OP HAT", "TOM", "CRASH"]
    static let count = 8

    private var sounds: [[Float]] = []
    private var sampleRate = 48_000.0
    // written on the main thread, read by audio: a new number = trigger / stop
    let triggers = UnsafeMutablePointer<Int>.allocate(capacity: Sampler.count)
    let stops = UnsafeMutablePointer<Int>.allocate(capacity: Sampler.count)
    /// Read by the UI: which slots are sounding now.
    let playing = UnsafeMutablePointer<Bool>.allocate(capacity: Sampler.count)
    // audio thread only
    private var seenTrig = [Int](repeating: 0, count: Sampler.count)
    private var seenStop = [Int](repeating: 0, count: Sampler.count)
    private var pos = [Int](repeating: -1, count: Sampler.count)     // -1 = silent
    private var fade = [Float](repeating: 1, count: Sampler.count)   // short fade when choked / stopped
    private var fading = [Bool](repeating: false, count: Sampler.count)
    let level: Float = 0.7
    /// LEVEL knob as a gain (1 = as made), written by the UI; `gain` follows it without clicks.
    let gainTarget: UnsafeMutablePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: 1); p.initialize(to: 1); return p }()
    private var gain: Float = 1

    init(sampleRate: Double) {
        triggers.initialize(repeating: 0, count: Sampler.count)
        stops.initialize(repeating: 0, count: Sampler.count)
        playing.initialize(repeating: false, count: Sampler.count)
        setSampleRate(sampleRate)
    }

    func setSampleRate(_ sr: Double) {
        sampleRate = sr
        sounds = Kit909.make(sr)
        for i in 0..<Sampler.count { pos[i] = -1 }
    }

    func trigger(_ i: Int) { triggers[i] += 1 }
    func stop(_ i: Int) { stops[i] += 1 }

    /// Called once per output sample by the mixer.
    @inline(__always) func tick() -> Double {
        var out: Float = 0
        for i in 0..<Sampler.count {
            if triggers[i] != seenTrig[i] {
                seenTrig[i] = triggers[i]
                pos[i] = 0; fade[i] = 1; fading[i] = false
                if i == 4 { fading[5] = true }          // closed hat chokes the open hat, like a 909
            }
            if stops[i] != seenStop[i] { seenStop[i] = stops[i]; fading[i] = true }
            let p = pos[i]
            guard p >= 0 else { continue }
            let s = sounds[i]
            if p >= s.count { pos[i] = -1; playing[i] = false; continue }
            if fading[i] {
                fade[i] -= 0.004                         // ~5 ms
                if fade[i] <= 0 { pos[i] = -1; playing[i] = false; continue }
            }
            out += s[p] * fade[i]
            pos[i] = p + 1
            playing[i] = true
        }
        gain += (gainTarget.pointee - gain) * 0.002
        return Double(out * level * gain)
    }
}

/// TR-909-style drum voices: pitch-swept sine kick with a click, tone + noise snare, three-burst clap,
/// metallic square-wave hats and cymbal.
enum Kit909 {
    static func make(_ sr: Double) -> [[Float]] {
        var rng = SystemRandomNumberGenerator()
        func noise() -> Double { Double.random(in: -1...1, using: &rng) }
        func buffer(_ seconds: Double, _ f: (Double, Int) -> Double) -> [Float] {
            let n = Int(seconds * sr)
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n { out[i] = Float(f(Double(i) / sr, i)) }
            return normalise(out)
        }
        func normalise(_ a: [Float], peak: Float = 0.9) -> [Float] {
            let m = a.reduce(0) { max($0, abs($1)) }
            guard m > 0 else { return a }
            let k = peak / m
            // 2 ms fade-out at the end so nothing clicks
            let tail = min(a.count, Int(0.002 * sr))
            return a.enumerated().map { i, v in
                let e = i >= a.count - tail ? Float(a.count - i) / Float(max(1, tail)) : 1
                return v * k * e
            }
        }
        // filters used while drawing the sounds
        struct HP { var a: Double; var x1 = 0.0, y1 = 0.0
            init(_ fc: Double, _ sr: Double) { a = 1 / (1 + 2 * .pi * fc / sr) }
            mutating func run(_ x: Double) -> Double { let y = a * (y1 + x - x1); x1 = x; y1 = y; return y } }
        struct BP { var b0 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0, x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            init(_ fc: Double, _ q: Double, _ sr: Double) {
                let w = 2 * .pi * fc / sr, al = sin(w) / (2 * q), a0 = 1 + al
                b0 = al / a0; b2 = -al / a0; a1 = -2 * cos(w) / a0; a2 = (1 - al) / a0 }
            mutating func run(_ x: Double) -> Double {
                let y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = x; y2 = y1; y1 = y; return y } }
        // six detuned square waves, the classic metallic source for hats and cymbals
        func metal(_ t: Double, _ scale: Double) -> Double {
            let f = [205.3, 304.4, 369.6, 522.7, 540.0, 800.0]
            return f.reduce(0) { $0 + (sin(2 * .pi * $1 * scale * t) >= 0 ? 1 : -1) } / 6
        }

        // 1 KICK: 909 kick sweeps from ~230 Hz down to ~50 Hz, slightly driven, with a short click
        var kPhase = 0.0
        var kHP = HP(1500, sr)
        let kick = buffer(0.55) { t, _ in
            let f = 50 + 180 * exp(-t / 0.028)
            kPhase += 2 * .pi * f / sr
            let body = tanh(1.6 * sin(kPhase)) * exp(-t / 0.22)
            let click = kHP.run(noise()) * exp(-t / 0.0025) * 0.6
            return body + click
        }
        // 2 SNARE: two tones and bright noise
        var sHP = HP(1800, sr)
        let snare = buffer(0.32) { t, _ in
            let tone = (sin(2 * .pi * 185 * t) + 0.6 * sin(2 * .pi * 330 * t)) * exp(-t / 0.06)
            let n = sHP.run(noise()) * exp(-t / 0.11)
            return 0.55 * tone + 0.8 * n
        }
        // 3 CLAP: three quick bursts and a tail of band-passed noise
        var cBP = BP(1150, 1.4, sr)
        let clap = buffer(0.4) { t, _ in
            let bursts = [0.0, 0.011, 0.022].reduce(0.0) { acc, s in
                t >= s && t < s + 0.011 ? max(acc, exp(-(t - s) / 0.004)) : acc }
            let tail = t >= 0.03 ? exp(-(t - 0.03) / 0.09) : 0
            return cBP.run(noise()) * max(bursts, tail) * 2.5
        }
        // 4 RIM: short knock
        var rBP = BP(1700, 3, sr)
        let rim = buffer(0.08) { t, _ in
            (sin(2 * .pi * 1700 * t) * 0.6 + sin(2 * .pi * 480 * t) * 0.5) * exp(-t / 0.012)
                + rBP.run(noise()) * exp(-t / 0.004) * 1.5
        }
        // 5 / 6 HATS: metallic source + noise, high-passed
        func hat(_ length: Double, _ decay: Double) -> [Float] {
            var h1 = HP(7000, sr), h2 = HP(7000, sr)
            return buffer(length) { t, _ in
                let src = metal(t, 1.0) * 0.7 + noise() * 0.5
                return h2.run(h1.run(src)) * exp(-t / decay)
            }
        }
        let closedHat = hat(0.12, 0.028)
        let openHat = hat(0.6, 0.17)
        // 7 TOM: low tom, falling pitch
        var tPhase = 0.0
        let tom = buffer(0.5) { t, _ in
            let f = 95 + 45 * exp(-t / 0.06)
            tPhase += 2 * .pi * f / sr
            return sin(tPhase) * exp(-t / 0.18) + noise() * 0.05 * exp(-t / 0.02)
        }
        // 8 CRASH: brighter metal, long decay
        var c1 = HP(5000, sr), c2 = HP(5000, sr)
        let crash = buffer(1.8) { t, _ in
            let src = metal(t, 1.73) * 0.5 + metal(t, 2.41) * 0.3 + noise() * 0.6
            return c2.run(c1.run(src)) * exp(-t / 0.55) * (t < 0.002 ? t / 0.002 : 1)
        }
        return [kick, normalise(snare, peak: 0.8), normalise(clap, peak: 0.8), normalise(rim, peak: 0.6),
                normalise(closedHat, peak: 0.55), normalise(openHat, peak: 0.55), normalise(tom, peak: 0.8),
                normalise(crash, peak: 0.5)]
    }
}

/// SAMPLER on the left decks (1 and 3): eight notes of A minor played on a simple analogue-style
/// synth that sits with the 909 kit (two detuned saws, a low-pass filter that opens on each hit).
/// Notes sound while their pad is held; the octave moves with − / + (or SHIFT + pad 1 / 2 on the DDJ).
final class NoteSynth {
    static let count = 8
    /// A natural minor, A2 up to A3 (MIDI note numbers) at octave 0.
    static let scale = [45, 47, 48, 50, 52, 53, 55, 57]
    static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    static func name(_ pad: Int, octave: Int) -> String {
        let n = scale[pad] + 12 * octave
        return names[n % 12] + "\(n / 12 - 1)"
    }

    // main thread writes, audio reads
    let gates = UnsafeMutablePointer<Bool>.allocate(capacity: NoteSynth.count)
    let triggers = UnsafeMutablePointer<Int>.allocate(capacity: NoteSynth.count)
    let octave = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    let level = 0.3
    /// LEVEL knob as a gain (1 = as made), written by the UI; `gain` follows it without clicks.
    let gainTarget: UnsafeMutablePointer<Double> = { let p = UnsafeMutablePointer<Double>.allocate(capacity: 1); p.initialize(to: 1); return p }()
    private var gain = 1.0

    private struct Voice {
        var seen = 0, freq = 110.0, p1 = 0.0, p2 = 0.0
        var env = 0.0, stage = 0          // 0 off, 1 attack, 2 decay/sustain, 3 release
        var fenv = 0.0
        var s1 = 0.0, s2 = 0.0            // filter state
    }
    private var voices = [Voice](repeating: Voice(), count: NoteSynth.count)
    private var sr = 48_000.0

    init(sampleRate: Double) {
        gates.initialize(repeating: false, count: NoteSynth.count)
        triggers.initialize(repeating: 0, count: NoteSynth.count)
        octave.initialize(to: 0)
        sr = sampleRate
    }
    func setSampleRate(_ s: Double) { sr = s }

    func noteOn(_ i: Int) { gates[i] = true; triggers[i] += 1 }
    func noteOff(_ i: Int) { gates[i] = false }
    func shiftOctave(_ d: Int) { octave.pointee = min(2, max(-2, octave.pointee + d)) }

    @inline(__always) private static func blep(_ t: Double, _ dt: Double) -> Double {
        if t < dt { let x = t / dt; return x + x - x * x - 1 }
        if t > 1 - dt { let x = (t - 1) / dt; return x * x + x + x + 1 }
        return 0
    }

    @inline(__always) func tick() -> Double {
        var out = 0.0
        let attack = 1 / (0.004 * sr), decayK = 1 / (0.35 * sr), release = 1 / (0.18 * sr)
        let sustain = 0.45
        for i in 0..<NoteSynth.count {
            var v = voices[i]
            if triggers[i] != v.seen {
                v.seen = triggers[i]
                let note = Double(NoteSynth.scale[i] + 12 * octave.pointee)
                v.freq = 440 * pow(2, (note - 69) / 12)
                v.stage = 1; v.fenv = 1
            }
            if v.stage == 0 { voices[i] = v; continue }
            if !gates[i] && v.stage != 3 { v.stage = 3 }
            switch v.stage {
            case 1: v.env += attack; if v.env >= 1 { v.env = 1; v.stage = 2 }
            case 2: v.env += (sustain - v.env) * decayK * 4
            default: v.env -= release * max(v.env, 0.05) * 3; if v.env <= 0.0005 { v.env = 0; v.stage = 0 }
            }
            v.fenv *= 1 - 1 / (0.12 * sr)
            // two saws, 7 cents apart
            let dt1 = v.freq / sr, dt2 = v.freq * 1.004 / sr
            v.p1 += dt1; if v.p1 >= 1 { v.p1 -= 1 }
            v.p2 += dt2; if v.p2 >= 1 { v.p2 -= 1 }
            let osc = (2 * v.p1 - 1 - NoteSynth.blep(v.p1, dt1)) + (2 * v.p2 - 1 - NoteSynth.blep(v.p2, dt2))
            // low-pass (TPT state-variable), opens with the filter envelope and follows the note
            let fc = min(sr * 0.4, v.freq * 2 + 2600 * v.fenv * v.fenv + 250)
            let g = tan(Double.pi * fc / sr), k = 1.1
            let a1 = 1 / (1 + g * (g + k)), a2 = g * a1, a3 = g * a2
            let x = osc * 0.5
            let v3 = x - v.s2, v1 = a1 * v.s1 + a2 * v3, v2 = v.s2 + a2 * v.s1 + a3 * v3
            v.s1 = 2 * v1 - v.s1; v.s2 = 2 * v2 - v.s2
            out += v2 * v.env
            voices[i] = v
        }
        gain += (gainTarget.pointee - gain) * 0.002
        return tanh(out * level * 1.5) / 1.5 * gain
    }
}
