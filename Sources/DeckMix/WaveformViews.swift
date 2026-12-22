import SwiftUI

enum WaveStyle: String, CaseIterable { case threeBand = "3-Band", rgb = "RGB" }

/// Waveform colour (the palette menu), like rekordbox's waveform colour setting. Each colours the
/// 3-band waveform's lows, mids and highs: the original blue / orange / white, or shades of one colour.
enum WaveColor: String, CaseIterable {
    case threeBand = "3-Band", blue = "Blue", red = "Red"
    private typealias RGB = (Double, Double, Double)
    private var rgb: (low: RGB, mid: RGB, high: RGB) {
        switch self {
        case .threeBand: return ((0.12, 0.38, 0.95), (0.98, 0.6, 0.15), (1, 1, 1))
        case .blue: return ((0.08, 0.30, 0.82), (0.25, 0.58, 1.0), (0.78, 0.90, 1.0))
        case .red: return ((0.72, 0.08, 0.10), (1.0, 0.36, 0.30), (1.0, 0.82, 0.76))
        }
    }
    private static func color(_ c: RGB) -> Color { Color(red: c.0, green: c.1, blue: c.2) }
    var low: Color { Self.color(rgb.low) }
    var mid: Color { Self.color(rgb.mid) }
    var high: Color { Self.color(rgb.high) }
    /// One-colour shade for the track list previews: 0 = the dark low colour, 0.5 = mid, 1 = the light high colour.
    func shade(_ t: Double) -> Color {
        let (a, b, f) = t < 0.5 ? (rgb.low, rgb.mid, t * 2) : (rgb.mid, rgb.high, (t - 0.5) * 2)
        return Color(red: a.0 + (b.0 - a.0) * f, green: a.1 + (b.1 - a.1) * f, blue: a.2 + (b.2 - a.2) * f)
    }
    nonisolated(unsafe) static var current = WaveColor(rawValue: UserDefaults.standard.string(forKey: "waveColor") ?? "") ?? .threeBand
}

/// Colour of an RGB-style column (low = red, mid = green, high = blue, each 0…1). With Blue or Red picked
/// it becomes a shade of that colour instead: darker for lows, lighter where there are more highs.
func rbColor(_ r: Double, _ g: Double, _ b: Double, lift: Double) -> Color {
    let wc = WaveColor.current
    if wc == .threeBand { return Color(red: lift + (1 - lift) * r, green: lift + (1 - lift) * g, blue: lift + (1 - lift) * b) }
    let t = (g + 2 * b) / max(0.001, 2 * (r + g + b))
    return wc.shade(0.15 + 0.85 * t)
}

private var lowColor: Color { WaveColor.current.low }
private var midColor: Color { WaveColor.current.mid }
private var highColor: Color { WaveColor.current.high }

/// Draws the waveform in the chosen style. `range(c)` gives the track-time span of column c.
func drawWaveform(_ gc: some Painter, _ w: Waveform, style: WaveStyle, size: CGSize, columns: Int,
                  range: (Int) -> (Double, Double)) {
    switch style {
    case .threeBand:
        let (lp, mp, hp) = bandPaths(w, size: size, columns: columns, range: range)
        gc.fill(lp, with: .color(lowColor))
        gc.fill(mp, with: .color(midColor))
        gc.fill(hp, with: .color(highColor))
    case .rgb:
        if let rb = w.rb {
            // fixed-width overview columns over rekordbox's own colour data
            let perCol = max(1, rb.count / max(1, columns))
            drawRB(gc, rb, size: size, n: perCol, cols: 0...(rb.count / perCol),
                   xOf: { CGFloat($0) * size.width / CGFloat(max(1, rb.count / perCol)) },
                   colW: size.width / CGFloat(max(1, rb.count / perCol)) + 0.3, average: true)
        } else {
            drawRGB(gc, w, size: size, columns: columns, range: range)
        }
    }
}

/// rekordbox's own RGB entry → colour and height. Bits 15-13 low (red), 12-10 mid (green),
/// 9-7 high (blue), 6-2 height (0-31) — the documented PWV5 layout, so highs show blue.
@inline(__always) func rbEntry(_ e: UInt16) -> (r: Int, g: Int, b: Int, h: Int) {
    (Int(e >> 13) & 7, Int(e >> 10) & 7, Int(e >> 7) & 7, Int(e >> 2) & 0x1F)
}

/// Draws rekordbox RGB entries [i0, i1) grouped into columns of n entries, at x positions given by `xOf`.
/// `average`: the whole-track overviews use each column's average loudness, scaled so the loudest
/// column fills the height (peaks would make nearly every column full height: a solid block).
private func drawRB(_ gc: some Painter, _ rb: [UInt16], size: CGSize, n: Int, cols: ClosedRange<Int>,
                    xOf: (Int) -> CGFloat, colW: CGFloat, average: Bool = false) {
    let mid = size.height / 2, half = size.height / 2 - 1
    var paths: [Int: Path] = [:]
    var cells: [(k: Int, key: Int, h: Double)] = []
    var top = 1.0
    for k in cols {
        let i0 = k * n, i1 = min(rb.count, i0 + n)
        guard i0 < i1 else { continue }
        var r = 0, g = 0, b = 0, h = 0, hs = 0
        for i in i0..<i1 {
            let e = rbEntry(rb[i])
            r += e.r; g += e.g; b += e.b; h = max(h, e.h); hs += e.h
        }
        let c = i1 - i0
        let hv = average ? Double(hs) / Double(c) : Double(h)
        top = max(top, hv)
        cells.append((k, ((r / c) * 8 + g / c) * 8 + b / c, hv))
    }
    let scale = average ? 31 / top : 1
    for cell in cells {
        let k = cell.k, key = cell.key
        let hh = max(0.6, CGFloat(cell.h * scale) / 31 * half)      // quiet parts still show a thin line
        paths[key, default: Path()].addRect(CGRect(x: xOf(k), y: mid - hh, width: colW, height: hh * 2))
    }
    // rekordbox shows these values lightened (soft pinks, salmon, light greens and cyans), not raw
    let lift = 0.32
    for (k, p) in paths {
        let r = Double(k / 64) / 7, g = Double((k / 8) % 8) / 7, b = Double(k % 8) / 7
        gc.fill(p, with: .color(rbColor(r, g, b, lift: lift)))
    }
}

/// Catmull-Rom through samples v(i) (taken at entry centres) at fractional index f, clamped at the ends.
@inline(__always) private func smoothAt(_ f: Double, _ count: Int, _ v: (Int) -> Double) -> Double {
    let i = Int(floor(f)), t = f - floor(f)
    let p0 = v(min(count - 1, max(0, i - 1))), p1 = v(min(count - 1, max(0, i)))
    let p2 = v(min(count - 1, max(0, i + 1))), p3 = v(min(count - 1, max(0, i + 2)))
    let t2 = t * t, t3 = t2 * t
    return 0.5 * (2 * p1 + (p2 - p0) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2 + (3 * p1 - p0 - 3 * p2 + p3) * t3)
}

/// Thin sub-columns (at most half a point wide) anchored to the track, for when one data entry is wider than a
/// point: the outline is a smooth curve through the entries instead of a staircase of blocks.
private struct SubColumns {
    let s: Int, subRate: Double, subW: CGFloat, range: ClosedRange<Int>
    init?(count: Int, rate: Double, t0: Double, pps: Double, width: CGFloat) {
        s = min(256, max(1, Int(ceil(2 * pps / rate))))      // half-point slices: smooth on Retina
        subRate = rate * Double(s)
        subW = CGFloat(pps / subRate)
        let j0 = max(0, Int(floor(t0 * subRate)) - 1)
        let j1 = min(count * s - 1, Int(ceil((t0 + Double(width) / pps) * subRate)) + 1)
        guard j0 <= j1 else { return nil }
        range = j0...j1
    }
    /// Fractional entry index at the centre of sub-column j.
    @inline(__always) func f(_ j: Int) -> Double { (Double(j) + 0.5) / Double(s) - 0.5 }
}

private func drawRBSmooth(_ gc: some Painter, _ rb: [UInt16], size: CGSize, t0: Double, pps: Double) {
    let count = rb.count
    guard let sc = SubColumns(count: count, rate: Waveform.rbRate, t0: t0, pps: pps, width: size.width) else { return }
    let mid = size.height / 2, half = size.height / 2 - 1
    let clampI = { (k: Int) in min(count - 1, max(0, k)) }
    var paths: [Int: Path] = [:]
    for j in sc.range {
        let f = sc.f(j)
        let h = min(31, max(0, smoothAt(f, count) { Double(rbEntry(rb[$0]).h) }))
        // colour blends between neighbouring entries (same palette, finer steps)
        let i = Int(floor(f)), t = f - floor(f)
        let a = rbEntry(rb[clampI(i)]), b = rbEntry(rb[clampI(i + 1)])
        let q = { (x: Int, y: Int) in Int(((Double(x) + Double(y - x) * t) / 7 * 15).rounded()) }
        let key = (q(a.r, b.r) * 16 + q(a.g, b.g)) * 16 + q(a.b, b.b)
        let hh = max(0.6, CGFloat(h) / 31 * half)
        let x = CGFloat((Double(j) / sc.subRate - t0) * pps)
        paths[key, default: Path()].addRect(CGRect(x: x, y: mid - hh, width: sc.subW + 0.25, height: hh * 2))
    }
    let lift = 0.32
    for (k, p) in paths {
        let r = Double(k / 256) / 15, g = Double((k / 16) % 16) / 15, b = Double(k % 16) / 15
        gc.fill(p, with: .color(rbColor(r, g, b, lift: lift)))
    }
}

/// Entries grouped in powers of two so a group is at least one point wide. Groups are fixed slices of
/// the track, so their values never change while scrolling.
private func groupSize(rate: Double, pps: Double) -> Int {
    var m = 1
    while Double(m) / rate * pps < 1 { m *= 2 }
    return m
}

/// Scrolling waveform drawn one device pixel at a time on the screen's pixel grid. Each pixel reads a
/// smooth curve through the (track-anchored) groups at its exact time, so the picture moves continuously
/// with no slices crossing pixel edges: nothing shimmers or flashes while it scrolls.
private func drawRBPixels(_ gc: some Painter, _ rb: [UInt16], size: CGSize, t0: Double, pps: Double, px: CGFloat) {
    let rate = Waveform.rbRate, count = rb.count
    guard count > 0 else { return }
    let m = groupSize(rate: rate, pps: pps)
    let gRate = rate / Double(m)
    let gCount = (count + m - 1) / m
    let t1 = t0 + Double(size.width) / pps
    let g0 = max(0, Int(floor(t0 * gRate)) - 2), g1 = min(gCount - 1, Int(ceil(t1 * gRate)) + 2)
    guard g0 <= g1 else { return }
    let n = g1 - g0 + 1
    var hs = [Double](repeating: 0, count: n), rs = hs, gs = hs, bs = hs
    for g in 0..<n {
        let i0 = (g0 + g) * m, i1 = min(count, i0 + m)
        var r = 0, gr = 0, b = 0, h = 0
        for i in i0..<i1 { let e = rbEntry(rb[i]); r += e.r; gr += e.g; b += e.b; h = max(h, e.h) }
        let c = Double(max(1, i1 - i0))
        hs[g] = Double(h); rs[g] = Double(r) / c; gs[g] = Double(gr) / c; bs[g] = Double(b) / c
    }
    let mid = size.height / 2, half = size.height / 2 - 1
    let end = Double(count) / rate
    var paths: [Int: Path] = [:]
    var x: CGFloat = 0
    while x < size.width {
        let t = t0 + Double(x + px / 2) / pps
        if t >= 0 && t <= end {
            let f = t * gRate - 0.5 - Double(g0)
            let h = min(31, max(0, smoothAt(f, n) { hs[$0] }))
            let i = min(n - 1, max(0, Int(floor(f)))), j = min(n - 1, i + 1), fr = min(1, max(0, f - floor(f)))
            let q = { (u: [Double]) in Int(((u[i] + (u[j] - u[i]) * fr) / 7 * 15).rounded()) }
            let key = (q(rs) * 16 + q(gs)) * 16 + q(bs)
            let hh = max(0.6, CGFloat(h) / 31 * half)
            paths[key, default: Path()].addRect(CGRect(x: x, y: mid - hh, width: px, height: hh * 2))
        }
        x += px
    }
    let lift = 0.32
    for (k, p) in paths {
        let r = Double(k / 256) / 15, g = Double((k / 16) % 16) / 15, b = Double(k % 16) / 15
        gc.fill(p, with: .color(rbColor(r, g, b, lift: lift)))
    }
}

/// 3-Band style drawn the same way: one device pixel at a time from smooth curves through fixed groups.
private func drawBandPixels(_ gc: some Painter, _ w: Waveform, size: CGSize, t0: Double, pps: Double, px: CGFloat) {
    let rate = w.hopRate, count = w.count
    guard count > 0 else { return }
    let m = groupSize(rate: rate, pps: pps)
    let gRate = rate / Double(m)
    let gCount = (count + m - 1) / m
    let t1 = t0 + Double(size.width) / pps
    let g0 = max(0, Int(floor(t0 * gRate)) - 2), g1 = min(gCount - 1, Int(ceil(t1 * gRate)) + 2)
    guard g0 <= g1 else { return }
    let n = g1 - g0 + 1
    var ls = [Double](repeating: 0, count: n), ms = ls, hs = ls
    for g in 0..<n {
        let i0 = (g0 + g) * m, i1 = min(count, i0 + m)
        var l: Float = 0, md: Float = 0, h: Float = 0
        for i in i0..<i1 { l = max(l, w.low[i]); md = max(md, w.mid[i]); h = max(h, w.high[i]) }
        ls[g] = Double(l); ms[g] = Double(md); hs[g] = Double(h)
    }
    let mid = size.height / 2, half = size.height / 2 - 1
    let end = Double(count) / rate
    var lp = Path(), mp = Path(), hp = Path()
    var x: CGFloat = 0
    while x < size.width {
        let t = t0 + Double(x + px / 2) / pps
        if t >= 0 && t <= end {
            let f = t * gRate - 0.5 - Double(g0)
            let lh = CGFloat(max(0, smoothAt(f, n) { ls[$0] })) * half * 0.95
            let mh = CGFloat(max(0, smoothAt(f, n) { ms[$0] })) * half * 0.72
            let hh = CGFloat(max(0, smoothAt(f, n) { hs[$0] })) * half * 0.45
            lp.addRect(CGRect(x: x, y: mid - lh, width: px, height: lh * 2))
            mp.addRect(CGRect(x: x, y: mid - mh, width: px, height: mh * 2))
            hp.addRect(CGRect(x: x, y: mid - hh, width: px, height: hh * 2))
        }
        x += px
    }
    gc.fill(lp, with: .color(lowColor)); gc.fill(mp, with: .color(midColor)); gc.fill(hp, with: .color(highColor))
}

/// Zoomed view: columns are fixed slices of the *track* (not of the screen), positioned with sub-pixel
/// precision, so the waveform glides smoothly while it scrolls instead of shimmering.
func drawZoomWaveform(_ gc: some Painter, _ w: Waveform, style: WaveStyle, size: CGSize, t0: Double, pps: Double,
                      px: CGFloat = 0.5) {
    let useRB = style == .rgb && w.rb != nil
    if useRB { drawRBPixels(gc, w.rb!, size: size, t0: t0, pps: pps, px: px); return }
    if style == .threeBand { drawBandPixels(gc, w, size: size, t0: t0, pps: pps, px: px); return }
    let rate = useRB ? Waveform.rbRate : w.hopRate
    let count = useRB ? w.rb!.count : w.count
    guard count > 0 else { return }
    if pps > rate {
        drawZoomSmooth(gc, w, useRB: useRB, style: style, size: size, t0: t0, pps: pps)
        return
    }
    let n = max(1, Int((rate / pps).rounded()))          // entries per column, about one point wide
    let colW = CGFloat(Double(n) / rate * pps)
    let first = max(0, Int(floor(t0 * rate / Double(n))) - 1)
    let last = min((count - 1) / n, Int(ceil((t0 + Double(size.width) / pps) * rate / Double(n))) + 1)
    guard first <= last else { return }
    let xOf = { (k: Int) -> CGFloat in CGFloat((Double(k * n) / rate - t0) * pps) }
    if useRB {
        drawRB(gc, w.rb!, size: size, n: n, cols: first...last, xOf: xOf, colW: colW + 0.25)
        return
    }
    let tOf = { (k: Int) -> (Double, Double) in (Double(k * n) / rate, Double(k * n + n) / rate) }
    switch style {
    case .threeBand:
        var lp = Path(), mp = Path(), hp = Path()
        let mid = size.height / 2, half = size.height / 2 - 1
        for k in first...last {
            let i0 = k * n, i1 = min(w.count, i0 + n)
            var l: Float = 0, m: Float = 0, h: Float = 0
            for i in i0..<i1 { l = max(l, w.low[i]); m = max(m, w.mid[i]); h = max(h, w.high[i]) }
            let x = xOf(k)
            let lh = CGFloat(l) * half * 0.95, mh = CGFloat(m) * half * 0.72, hh = CGFloat(h) * half * 0.45
            lp.addRect(CGRect(x: x, y: mid - lh, width: colW + 0.25, height: lh * 2))
            mp.addRect(CGRect(x: x, y: mid - mh, width: colW + 0.25, height: mh * 2))
            hp.addRect(CGRect(x: x, y: mid - hh, width: colW + 0.25, height: hh * 2))
        }
        gc.fill(lp, with: .color(lowColor)); gc.fill(mp, with: .color(midColor)); gc.fill(hp, with: .color(highColor))
    case .rgb:
        // no rekordbox analysis for this file: our own estimate, drawn on the same fixed slices
        let cols = last - first + 1
        gc.translated(xOf(first), 0) { g2 in
            drawRGB(g2, w, size: CGSize(width: colW * CGFloat(cols), height: size.height), columns: cols) { c in tOf(first + c) }
        }
    }
}

/// Zoomed in past one entry per point: smooth curves through the entries, in every style.
private func drawZoomSmooth(_ gc: some Painter, _ w: Waveform, useRB: Bool, style: WaveStyle, size: CGSize, t0: Double, pps: Double) {
    if useRB { drawRBSmooth(gc, w.rb!, size: size, t0: t0, pps: pps); return }
    let count = w.count
    guard let sc = SubColumns(count: count, rate: w.hopRate, t0: t0, pps: pps, width: size.width) else { return }
    let xOf = { (j: Int) in CGFloat((Double(j) / sc.subRate - t0) * pps) }
    let at = { (a: [Float], f: Double) in Float(max(0, smoothAt(f, count) { Double(a[$0]) })) }
    switch style {
    case .threeBand:
        var lp = Path(), mp = Path(), hp = Path()
        let mid = size.height / 2, half = size.height / 2 - 1
        for j in sc.range {
            let f = sc.f(j), x = xOf(j)
            let lh = CGFloat(at(w.low, f)) * half * 0.95, mh = CGFloat(at(w.mid, f)) * half * 0.72, hh = CGFloat(at(w.high, f)) * half * 0.45
            lp.addRect(CGRect(x: x, y: mid - lh, width: sc.subW + 0.25, height: lh * 2))
            mp.addRect(CGRect(x: x, y: mid - mh, width: sc.subW + 0.25, height: mh * 2))
            hp.addRect(CGRect(x: x, y: mid - hh, width: sc.subW + 0.25, height: hh * 2))
        }
        gc.fill(lp, with: .color(lowColor)); gc.fill(mp, with: .color(midColor)); gc.fill(hp, with: .color(highColor))
    case .rgb:
        drawRGBColumns(gc, w, size: size, cols: sc.range, xOf: xOf, barW: sc.subW + 0.25) { j in
            let f = sc.f(j)
            return (at(w.low, f), at(w.mid, f), at(w.high, f), at(w.peak, f))
        }
    }
}

/// rekordbox-style RGB: thin spiky columns, each coloured by how strong its bass (red), mids (green)
/// and highs (blue) are compared with their typical level in the track; light, slightly pastel colours.
private func drawRGB(_ gc: some Painter, _ w: Waveform, size: CGSize, columns: Int, range: (Int) -> (Double, Double)) {
    let colW = size.width / CGFloat(columns)
    drawRGBColumns(gc, w, size: size, cols: 0...max(0, columns - 1), xOf: { CGFloat($0) * colW }, barW: max(1, colW * 0.85)) { c in
        let (t0, t1) = range(c)
        var i0 = Int(t0 * w.hopRate), i1 = Int(t1 * w.hopRate)
        if i1 <= 0 || i0 >= w.count { return nil }
        i0 = max(0, i0); i1 = min(w.count, max(i1, i0 + 1))
        var l: Float = 0, m: Float = 0, h: Float = 0, p: Float = 0
        for i in i0..<i1 { l = max(l, w.low[i]); m = max(m, w.mid[i]); h = max(h, w.high[i]); p = max(p, w.peak[i]) }
        return (l, m, h, p)
    }
}

/// Our own RGB estimate for columns `cols`; `values(c)` gives the band levels and peak of column c.
private func drawRGBColumns(_ gc: some Painter, _ w: Waveform, size: CGSize, cols: ClosedRange<Int>,
                            xOf: (Int) -> CGFloat, barW: CGFloat,
                            values: (Int) -> (Float, Float, Float, Float)?) {
    let mid = size.height / 2, half = size.height / 2 - 1
    let levels = 10
    var paths: [Int: Path] = [:]
    for c in cols {
        guard let (l, m, h, p) = values(c) else { continue }
        // each band against its own typical level, then sharpened so the dominant band shows
        var r = pow(l / w.lowRef, 1.6), g = pow(m / w.midRef, 1.6), b = pow(h / w.highRef, 1.6)
        let mx = max(r, max(g, b))
        guard mx > 0.0001, p > 0.004 else { continue }
        r /= mx; g /= mx; b /= mx
        let q = { (v: Float) in Int((v * Float(levels - 1)).rounded()) }
        let key = (q(r) * levels + q(g)) * levels + q(b)
        let hh = CGFloat(pow(p, 1.25)) * half * 0.82
        paths[key, default: Path()].addRect(CGRect(x: xOf(c), y: mid - hh, width: barW, height: hh * 2))
    }
    for (k, path) in paths {
        let n = Double(levels - 1)
        let r = Double(k / (levels * levels)) / n, g = Double((k / levels) % levels) / n, b = Double(k % levels) / n
        // pastel lift towards white, like rekordbox's RGB palette
        let lift = 0.28
        gc.fill(path, with: .color(rbColor(r, g, b, lift: lift)))
    }
}

private func bandPaths(_ w: Waveform, size: CGSize, columns: Int, range: (Int) -> (Double, Double)) -> (Path, Path, Path) {
    var lp = Path(), mp = Path(), hp = Path()
    let mid = size.height / 2, half = size.height / 2 - 1
    let colW = size.width / CGFloat(columns)
    for c in 0..<columns {
        let (t0, t1) = range(c)
        var i0 = Int(t0 * w.hopRate), i1 = Int(t1 * w.hopRate)
        if i1 <= 0 || i0 >= w.count { continue }
        i0 = max(0, i0); i1 = min(w.count, max(i1, i0 + 1))
        var l: Float = 0, m: Float = 0, h: Float = 0
        for i in i0..<i1 { l = max(l, w.low[i]); m = max(m, w.mid[i]); h = max(h, w.high[i]) }
        let x = CGFloat(c) * colW
        let lh = CGFloat(l) * half * 0.95, mh = CGFloat(m) * half * 0.72, hh = CGFloat(h) * half * 0.45
        lp.addRect(CGRect(x: x, y: mid - lh, width: colW, height: lh * 2))
        mp.addRect(CGRect(x: x, y: mid - mh, width: colW, height: mh * 2))
        hp.addRect(CGRect(x: x, y: mid - hh, width: colW, height: hh * 2))
    }
    return (lp, mp, hp)
}

/// Scrolling zoomed waveform with beat grid, cues and loop, playhead in the middle.
struct ZoomWaveform: View {
    @Environment(AppModel.self) private var app
    let deck: DeckModel
    @State private var lastDrag: CGFloat = 0

    var body: some View {
        let accent = V.deck[deck.index]
        ZStack(alignment: .topLeading) {
            V.widgetBg
            if let w = deck.waveform {
                let style = app.waveStyle, zoom = app.zoomSeconds, scale = scale
                LiveCanvas { gc, size in
                    draw(gc, size, w, style: style, zoom: zoom, scale: scale)
                }
            } else {
                if deck.loading {
                    Text("Loading…").font(V.font(12)).foregroundStyle(V.iconOff)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Text("\(deck.index + 1)")
                .font(V.font(11))
                .foregroundStyle(.black)
                .frame(width: 18, height: 18)
                .background(RoundedRectangle(cornerRadius: V.rounding).fill(accent))
                .padding(4)
        }
        .clipped()
        .background(GeometryReader { g in
            Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, v in width = v }
        })
        .contentShape(Rectangle())
        // Press and hold on a playing track: it stops, and plays on when you let go (dragging meanwhile
        // scratches). On a stopped track, dragging moves through it.
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                guard deck.hasTrack else { return }
                if g.translation == .zero && lastDrag == 0 && deck.playing { deck.holdPlatter(true) }
                let dx = g.translation.width - lastDrag
                lastDrag = g.translation.width
                if dx == 0 { return }
                if deck.platterHeld { deck.movePlatter(-Double(dx) / pxPerSecond) }
                else { deck.seek(deck.position - Double(dx) / pxPerSecond) }
            }
            .onEnded { _ in lastDrag = 0; deck.holdPlatter(false) })
        .trackDrop(deck: deck.index)
    }

    @State private var width: CGFloat = 1000
    @Environment(\.displayScale) private var scale
    /// The view shows `app.zoomSeconds` of real time: at +10 % tempo that is 10 % more of the track, so
    /// beats are spaced by their played length and synced decks line up on screen.
    private var span: Double { app.zoomSeconds * max(0.05, 1 + deck.pitch) }
    private var pxPerSecond: Double { Double(max(width, 100)) / span }

    private func draw(_ gc: any Painter, _ size: CGSize, _ w: Waveform, style: WaveStyle, zoom: Double, scale: CGFloat) {
        let pos = deck.position
        let span = zoom * max(0.05, 1 + deck.pitch)
        let pps = Double(size.width) / span
        let t0 = pos - span / 2
        // loop region
        if let a = deck.loopIn, let b = deck.loopOut {
            let x0 = (a - t0) * pps, x1 = (b - t0) * pps
            gc.fill(Path(CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)),
                    with: .color((deck.loopActive ? Color.orange : Color.gray).opacity(0.22)))
        }

        // Beat grid: every beat is the same stable line, one device pixel wide and snapped to the pixel
        // grid (no anti-aliased shimmer while it scrolls). Triangles along the top mark beats; bars get
        // a bigger red one.
        let px = 1 / max(1, scale)
        let snap = { (x: Double) -> CGFloat in CGFloat((x / Double(px)).rounded()) * px }
        var beats: [(x: CGFloat, k: Int)] = []
        if let bl = deck.beatLength, bl > 0.1 {
            var k = ceil((t0 - deck.firstBeat) / bl)
            while true {
                let t = deck.firstBeat + k * bl
                let x = (t - t0) * pps
                if x > Double(size.width) + 8 || t > deck.duration { break }
                if t >= 0 { beats.append((snap(x), Int(k))) }
                k += 1
            }
        }
        func isBar(_ k: Int) -> Bool { ((k % 4) + 4) % 4 == 0 }
        let h = size.height

        drawZoomWaveform(gc, w, style: style, size: size, t0: t0, pps: pps, px: px)

        var beatLines = Path(), barLines = Path(), beatTris = Path(), barTris = Path()
        for b in beats {
            let line = CGRect(x: b.x, y: 0, width: px, height: h)
            let cx = b.x + px / 2
            var tri = Path()
            let tw: CGFloat = isBar(b.k) ? 5 : 3, th: CGFloat = isBar(b.k) ? 7 : 4
            tri.move(to: CGPoint(x: cx - tw, y: 0)); tri.addLine(to: CGPoint(x: cx + tw, y: 0)); tri.addLine(to: CGPoint(x: cx, y: th))
            tri.closeSubpath()
            if isBar(b.k) { barLines.addRect(line); barTris.addPath(tri) } else { beatLines.addRect(line); beatTris.addPath(tri) }
        }
        gc.fill(beatLines, with: .color(.white.opacity(0.45)))
        gc.fill(barLines, with: .color(Color(red: 1, green: 0.3, blue: 0.3).opacity(0.75)))
        gc.fill(beatTris, with: .color(.white.opacity(0.85)))
        gc.fill(barTris, with: .color(Color(red: 1, green: 0.3, blue: 0.3)))

        // cue + hot cues
        func marker(_ t: Double, _ color: Color, _ label: String?) {
            let x = (t - t0) * pps
            guard x > -10 && x < Double(size.width) + 10 else { return }
            var tri = Path()
            tri.move(to: CGPoint(x: x - 6, y: 0)); tri.addLine(to: CGPoint(x: x + 6, y: 0)); tri.addLine(to: CGPoint(x: x, y: 8))
            gc.fill(tri, with: .color(color))
            gc.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height)), with: .color(color.opacity(0.6)))
            if let label {
                gc.label(label, size: 9, color: color, at: CGPoint(x: x + 4, y: 14))
            }
        }
        // CUE point: a bigger orange marker, top and bottom, with its name
        do {
            let x = (deck.cuePoint - t0) * pps
            if x > -12 && x < Double(size.width) + 12 {
                let h = size.height
                var tri = Path()
                tri.move(to: CGPoint(x: x - 8, y: 0)); tri.addLine(to: CGPoint(x: x + 8, y: 0)); tri.addLine(to: CGPoint(x: x, y: 10))
                tri.move(to: CGPoint(x: x - 8, y: h)); tri.addLine(to: CGPoint(x: x + 8, y: h)); tri.addLine(to: CGPoint(x: x, y: h - 10))
                gc.fill(tri, with: .color(V.orange))
                gc.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: h)), with: .color(V.orange.opacity(0.85)))
                gc.label("CUE", size: 9, color: V.orange, at: CGPoint(x: x + 5, y: h - 16))
            }
        }
        for (i, h) in deck.hotCues.enumerated() {
            if let h { marker(h, V.hotCue[i], String(UnicodeScalar(65 + i)!)) }
        }

        // playhead
        let cx = size.width / 2
        gc.fill(Path(CGRect(x: cx - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
        gc.fill(Path(CGRect(x: cx - 0.5, y: 0, width: 1, height: size.height)), with: .color(.red))
    }
}

/// Whole-track overview; click or drag to seek.
struct OverviewWaveform: View {
    @Environment(AppModel.self) private var app
    let deck: DeckModel
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Color.clear
                if let w = deck.waveform, deck.duration > 0 {
                    let colour = app.waveColor
                    Canvas { gc, size in
                        _ = colour      // redraw when the waveform colour changes
                        let cols = max(1, Int(size.width))
                        let d = deck.duration
                        drawWaveform(gc, w, style: app.waveStyle, size: size, columns: cols) { c in
                            (Double(c) / Double(cols) * d, Double(c + 1) / Double(cols) * d)
                        }
                        for (i, h) in deck.hotCues.enumerated() {
                            if let h {
                                let x = h / d * size.width
                                gc.fill(Path(CGRect(x: x, y: 0, width: 2, height: 5)), with: .color(V.hotCue[i]))
                            }
                        }
                        // CUE point: orange line with a triangle underneath
                        let cx = deck.cuePoint / d * size.width
                        gc.fill(Path(CGRect(x: cx - 0.5, y: 0, width: 1.5, height: size.height)), with: .color(V.orange.opacity(0.8)))
                        var tri = Path()
                        tri.move(to: CGPoint(x: cx - 5, y: size.height)); tri.addLine(to: CGPoint(x: cx + 5, y: size.height))
                        tri.addLine(to: CGPoint(x: cx, y: size.height - 7)); tri.closeSubpath()
                        gc.fill(tri, with: .color(V.orange))
                    }
                    LiveCanvas(interval: 1.0 / 20) { gc, size in
                        guard deck.duration > 0 else { return }
                        let x = CGFloat(deck.position / deck.duration) * size.width
                        gc.fill(Path(CGRect(x: 0, y: 0, width: max(0, x), height: size.height)), with: .color(Color.black.opacity(0.45)))
                        gc.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard deck.duration > 0 else { return }
                deck.seek(Double(g.location.x / geo.size.width) * deck.duration)
            })
        }
        .clipShape(RoundedRectangle(cornerRadius: V.rounding))
    }
}

extension Notification.Name {
    static let loadURL = Notification.Name("DeckMix.loadURL")
}
