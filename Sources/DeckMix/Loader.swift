import AVFoundation
import Foundation

/// 3-band waveform (rekordbox "3Band" style): per-hop peaks of low, mid and high, each 0...1.
struct Waveform {
    let hopRate: Double          // hops per second
    let low: [Float]
    let mid: [Float]
    let high: [Float]
    let peak: [Float]            // overall amplitude (RGB view)
    /// Typical level of each band (mean), so the RGB view compares each band with itself.
    var lowRef: Float = 1, midRef: Float = 1, highRef: Float = 1
    /// rekordbox's own colour waveform (PWV5, 150 entries/s): 3-bit R, B, G and a 5-bit height.
    var rb: [UInt16]? = nil
    static let rbRate = 150.0
    var count: Int { low.count }
}

struct LoadedTrack {
    let buffer: TrackBuffer
    let waveform: Waveform
    let detectedBPM: Double?
    let detectedFirstBeat: Double?
    let firstSound: Double
}

enum TrackLoader {
    static let hopsPerSecond = 150.0

    static func load(_ url: URL, analyseTempo: Bool, anlz: String? = nil) throws -> LoadedTrack {
        let file = try AVAudioFile(forReading: url)
        let fmt = file.processingFormat
        let sr = fmt.sampleRate
        let chans = Int(fmt.channelCount)
        var cap = max(Int(file.length), 1) + 16_384
        var l = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        var r = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        let chunk: AVAudioFrameCount = 65_536
        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else {
            throw NSError(domain: "Load", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported format"])
        }
        var n = 0
        while true {
            do { try file.read(into: pcm, frameCount: chunk) } catch { if n > 0 { break } else { throw error } }
            let got = Int(pcm.frameLength)
            if got == 0 { break }
            if n + got > cap {
                let newCap = (n + got) * 2
                let nl = UnsafeMutablePointer<Float>.allocate(capacity: newCap)
                let nr = UnsafeMutablePointer<Float>.allocate(capacity: newCap)
                nl.update(from: l, count: n); nr.update(from: r, count: n)
                l.deallocate(); r.deallocate()
                l = nl; r = nr; cap = newCap
            }
            guard let data = pcm.floatChannelData else { break }
            (l + n).update(from: data[0], count: got)
            (r + n).update(from: data[chans > 1 ? 1 : 0], count: got)
            n += got
        }
        guard n > 0 else {
            l.deallocate(); r.deallocate()
            throw NSError(domain: "Load", code: 2, userInfo: [NSLocalizedDescriptionKey: "Empty audio file"])
        }
        let buffer = TrackBuffer(l: l, r: r, frames: n, sampleRate: sr)
        var (wave, onset, firstSound) = analyse(buffer)
        if let anlz { wave.rb = readRekordboxRGB(anlz) }
        var bpm: Double?, first: Double?
        if analyseTempo, let est = estimateTempo(onset: onset, hopRate: wave.hopRate) {
            bpm = est.bpm; first = est.firstBeat
        }
        return LoadedTrack(buffer: buffer, waveform: wave, detectedBPM: bpm, detectedFirstBeat: first, firstSound: firstSound)
    }

    /// Reads the PWV5 section (colour waveform detail) of a rekordbox .EXT analysis file.
    /// Layout as documented by Deep Symmetry (crate-digger / beat-link).
    static func readRekordboxRGB(_ path: String) -> [UInt16]? {
        guard let d = FileManager.default.contents(atPath: path), d.count > 28 else { return nil }
        let b = [UInt8](d)
        func u32(_ o: Int) -> Int { Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) }
        guard b[0] == 0x50, b[1] == 0x4D, b[2] == 0x41, b[3] == 0x49 else { return nil }   // "PMAI"
        var o = u32(4)
        while o + 24 <= b.count {
            let lenHeader = u32(o + 4), lenTag = u32(o + 8)
            guard lenTag > 0 else { break }
            if b[o] == 0x50, b[o + 1] == 0x57, b[o + 2] == 0x56, b[o + 3] == 0x35 {      // "PWV5"
                let entryBytes = u32(o + 12), count = u32(o + 16)
                let start = o + lenHeader
                guard entryBytes == 2, start + count * 2 <= b.count else { return nil }
                return (0..<count).map { UInt16(b[start + $0 * 2]) << 8 | UInt16(b[start + $0 * 2 + 1]) }
            }
            o += lenTag
        }
        return nil
    }

    /// One pass: band peaks for the waveform and an onset curve (mostly kick drum) for tempo.
    static func analyse(_ b: TrackBuffer) -> (Waveform, [Float], Double) {
        let sr = b.sampleRate
        let hop = max(1, Int((sr / hopsPerSecond).rounded()))
        let hopRate = sr / Double(hop)
        let count = b.frames / hop
        var low = [Float](repeating: 0, count: count)
        var mid = [Float](repeating: 0, count: count)
        var high = [Float](repeating: 0, count: count)
        var peak = [Float](repeating: 0, count: count)
        var eLow = [Float](repeating: 0, count: count)
        var eAll = [Float](repeating: 0, count: count)
        let aLow = Float(exp(-2 * Double.pi * 200 / sr))
        let aMid = Float(exp(-2 * Double.pi * 2500 / sr))
        var lp1: Float = 0, lp2: Float = 0
        var firstSound = -1.0
        for h in 0..<count {
            var pl: Float = 0, pm: Float = 0, ph: Float = 0, el: Float = 0, ea: Float = 0, pk: Float = 0
            let base = h * hop
            for j in base..<(base + hop) {
                let x = 0.5 * (b.l[j] + b.r[j])
                lp1 = x + (lp1 - x) * aLow
                lp2 = x + (lp2 - x) * aMid
                let lo = lp1, mi = lp2 - lp1, hi = x - lp2
                pl = max(pl, abs(lo)); pm = max(pm, abs(mi)); ph = max(ph, abs(hi))
                el += lo * lo; ea += x * x
                pk = max(pk, abs(x))
            }
            low[h] = pl; mid[h] = pm; high[h] = ph; peak[h] = pk
            eLow[h] = el / Float(hop); eAll[h] = ea / Float(hop)
            if firstSound < 0 && max(pl, max(pm, ph)) > 0.01 { firstSound = Double(h) / hopRate }
        }
        func normalise(_ a: inout [Float]) {
            let m = a.max() ?? 0
            if m > 0 { let s = 1 / m; for i in a.indices { a[i] *= s } }
        }
        normalise(&low); normalise(&mid); normalise(&high); normalise(&peak)

        var onset = [Float](repeating: 0, count: count)
        if count > 1 {
            for h in 1..<count {
                let dl = log1p(1000 * eLow[h]) - log1p(1000 * eLow[h - 1])
                let da = log1p(1000 * eAll[h]) - log1p(1000 * eAll[h - 1])
                onset[h] = max(0, dl) + 0.4 * max(0, da)
            }
        }
        func ref(_ a: [Float]) -> Float {
            let loud = a.filter { $0 > 0.02 }
            return loud.isEmpty ? 1 : max(0.02, loud.reduce(0, +) / Float(loud.count))
        }
        var w = Waveform(hopRate: hopRate, low: low, mid: mid, high: high, peak: peak)
        w.lowRef = ref(low); w.midRef = ref(mid); w.highRef = ref(high)
        return (w, onset, max(0, firstSound))
    }

    /// Autocorrelation for the tempo, then a comb search over the whole track for BPM and the first beat.
    static func estimateTempo(onset raw: [Float], hopRate hr: Double) -> (bpm: Double, firstBeat: Double)? {
        let n = raw.count
        guard n > Int(hr * 10) else { return nil }
        let mean = raw.reduce(0, +) / Float(n)
        let o = raw.map { Double($0 - mean) }

        let minLag = Int(floor(60 * hr / 190)), maxLag = Int(ceil(60 * hr / 60))
        guard maxLag * 2 < n else { return nil }
        var acf = [Double](repeating: 0, count: maxLag * 2 + 2)
        let span = min(n, Int(hr * 120))          // up to two minutes from the middle
        let start = max(0, (n - span) / 2)
        for lag in minLag...(maxLag * 2 + 1) where lag < acf.count {
            var s = 0.0
            var i = start
            let end = start + span - lag
            while i < end { s += o[i] * o[i + lag]; i += 1 }
            acf[lag] = s
        }
        var bestLag = 0.0, bestScore = -Double.infinity
        for lag in minLag...maxLag {
            let bpm = 60 * hr / Double(lag)
            let w = exp(-0.5 * pow(log2(bpm / 125) / 0.7, 2))
            var sc = acf[lag]
            if 2 * lag < acf.count { sc += 0.5 * acf[2 * lag] }
            sc *= w
            if sc > bestScore {
                bestScore = sc
                // parabolic refinement
                let a = acf[lag - 1], b = acf[lag], c = acf[lag + 1]
                let d = a - 2 * b + c
                bestLag = Double(lag) + (d != 0 ? 0.5 * (a - c) / d : 0)
            }
        }
        guard bestLag > 0 else { return nil }
        var bpm = 60 * hr / bestLag
        while bpm < 88 { bpm *= 2 }
        while bpm >= 176 { bpm /= 2 }

        // Fine search: score = best comb alignment over the whole track.
        func comb(_ b: Double) -> (Double, Double) {
            let period = 60 * hr / b
            var best = -Double.infinity, bestPhase = 0.0
            var ph = 0.0
            while ph < period {
                var s = 0.0, t = ph
                while t < Double(n - 1) {
                    let i = Int(t), f = t - Double(i)
                    s += raw[i].d * (1 - f) + raw[i + 1].d * f
                    t += period
                }
                if s > best { best = s; bestPhase = ph }
                ph += 1
            }
            return (best, bestPhase)
        }
        var bestB = bpm, bestS = -Double.infinity
        var b = bpm * 0.985
        while b <= bpm * 1.015 {
            let (s, _) = comb(b)
            if s > bestS { bestS = s; bestB = b }
            b += 0.02
        }
        // Coarse phase for the comb winner (quarter-hop steps).
        var period = 60 * hr / bestB
        var phase = 0.0
        do {
            var bestP = -Double.infinity, ph = 0.0
            while ph < period {
                var s = 0.0, t = ph
                while t < Double(n - 1) {
                    let i = Int(t), f = t - Double(i)
                    s += raw[i].d * (1 - f) + raw[i + 1].d * f
                    t += period
                }
                if s > bestP { bestP = s; phase = ph }
                ph += 0.25
            }
        }

        // Fit the grid to the real beats over the whole track (weighted least squares),
        // so it stays on the beat at the start and the end, not just in the middle.
        let om = raw.reduce(0, +).d / Double(n)
        let sd = (raw.reduce(0.0) { $0 + pow($1.d - om, 2) } / Double(n)).squareRoot()
        let thr = om + sd
        func beatsNear(_ P: Double, _ phi: Double) -> [(k: Double, x: Double, w: Double)] {
            var pts: [(Double, Double, Double)] = []
            var k = 0
            let win = max(1, Int(0.12 * P))
            while true {
                let pred = phi + Double(k) * P
                if pred >= Double(n - 2) { break }
                if pred > 1 {
                    let c = Int(pred.rounded())
                    var bi = -1, bv: Float = 0
                    for i in max(1, c - win)...min(n - 2, c + win) where raw[i] > bv { bv = raw[i]; bi = i }
                    if bi > 0 && bv.d > thr {
                        let y0 = raw[bi - 1].d, y1 = bv.d, y2 = raw[bi + 1].d
                        let den = y0 - 2 * y1 + y2
                        let x = Double(bi) + (den != 0 ? 0.5 * (y0 - y2) / den : 0)
                        pts.append((Double(k), x, bv.d))
                    }
                }
                k += 1
            }
            return pts
        }
        func fit(_ P0: Double, _ phi0: Double, fixedPeriod: Bool) -> (P: Double, phi: Double, rms: Double)? {
            var P = P0, phi = phi0
            var rms = Double.infinity
            for _ in 0..<4 {
                let pts = beatsNear(P, phi)
                guard pts.count >= 16 else { return nil }
                var sw = 0.0, sk = 0.0, sx = 0.0, skk = 0.0, skx = 0.0
                for p in pts { sw += p.w; sk += p.w * p.k; sx += p.w * p.x; skk += p.w * p.k * p.k; skx += p.w * p.k * p.x }
                if fixedPeriod {
                    phi = (sx - P * sk) / sw
                } else {
                    let den = sw * skk - sk * sk
                    guard den != 0 else { return nil }
                    P = (sw * skx - sk * sx) / den
                    phi = (sx - P * sk) / sw
                }
                var e = 0.0
                for p in pts { e += p.w * pow(p.x - (phi + p.k * P), 2) }
                rms = (e / sw).squareRoot()
            }
            return (P, phi, rms)
        }
        if let free = fit(period, phase, fixedPeriod: false), abs(free.P - period) < period * 0.02 {
            period = free.P; phase = free.phi
            // Most dance music sits on a whole BPM: take it only if it fits the beats as well.
            let whole = (60 * hr / free.P).rounded()
            if abs(60 * hr / free.P - whole) < 0.1, let w = fit(60 * hr / whole, free.phi, fixedPeriod: true),
               w.rms <= free.rms * 1.15 + 0.05 {
                period = w.P; phase = w.phi
            }
        }
        var first = phase.truncatingRemainder(dividingBy: period)
        if first < 0 { first += period }
        return (60 * hr / period, first / hr)
    }
}

private extension Float { var d: Double { Double(self) } }
