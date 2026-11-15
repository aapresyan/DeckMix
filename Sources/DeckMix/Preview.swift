import SwiftUI

/// Small colour waveform for the track list, made from rekordbox's own RGB analysis (PWV5),
/// squeezed into a fixed number of columns. Loaded off the main thread and cached.
final class PreviewCache: @unchecked Sendable {
    static let shared = PreviewCache()
    static let columns = 220
    final class Box { let cols: [UInt16]; init(_ c: [UInt16]) { cols = c } }
    private let cache = NSCache<NSString, Box>()
    private let queue = DispatchQueue(label: "DeckMix.previews", qos: .utility)

    func cached(_ path: String) -> [UInt16]? { cache.object(forKey: path as NSString)?.cols }

    func load(_ path: String) async -> [UInt16]? {
        if let c = cached(path) { return c }
        return await withCheckedContinuation { cont in
            queue.async {
                if let c = self.cached(path) { cont.resume(returning: c); return }
                guard let rb = TrackLoader.readRekordboxRGB(path), !rb.isEmpty else { cont.resume(returning: nil); return }
                let n = Self.columns
                var out = [UInt16](repeating: 0, count: n)
                var heights = [Double](repeating: 0, count: n)
                for c in 0..<n {
                    let i0 = c * rb.count / n, i1 = max(i0 + 1, (c + 1) * rb.count / n)
                    var r = 0, g = 0, b = 0, h = 0
                    for i in i0..<min(i1, rb.count) {
                        let e = rbEntry(rb[i]); r += e.r; g += e.g; b += e.b; h += e.h
                    }
                    let k = max(1, min(i1, rb.count) - i0)
                    heights[c] = Double(h) / Double(k)       // average, not peak: shows breakdowns and drops
                    // packed back into the PWV5 layout so rbEntry reads it (height filled in below)
                    out[c] = UInt16(r / k) << 13 | UInt16(g / k) << 10 | UInt16(b / k) << 7
                }
                // scale so the loudest part fills the row and quieter parts stand out
                let top = max(1, heights.max() ?? 1)
                for c in 0..<n { out[c] |= UInt16(min(31, (heights[c] / top * 31).rounded())) << 2 }
                self.cache.setObject(Box(out), forKey: path as NSString)
                cont.resume(returning: out)
            }
        }
    }
}

struct WavePreview: View {
    @Environment(AppModel.self) private var app
    let track: Track
    @State private var cols: [UInt16]?

    var body: some View {
        let wc = app.waveColor
        Canvas { gc, size in
            guard let cols, !cols.isEmpty else { return }
            let mid = size.height / 2, half = size.height / 2
            let w = size.width / CGFloat(cols.count)
            if wc != .threeBand {
                // Blue / Red waveform colour: shades of one colour, lighter where there are more highs
                var paths: [Int: Path] = [:]
                for (c, e) in cols.enumerated() {
                    let v = rbEntry(e)
                    let hh = max(0.5, CGFloat(v.h) / 31 * half)
                    let sum = max(1, v.r + v.g + v.b)
                    let t = Int((Double(v.g + 2 * v.b) / Double(2 * sum) * 8).rounded())   // 0 lows … 8 highs
                    paths[t, default: Path()].addRect(CGRect(x: CGFloat(c) * w, y: mid - hh, width: w + 0.2, height: hh * 2))
                }
                for (t, p) in paths { gc.fill(p, with: .color(wc.shade(0.15 + 0.85 * Double(t) / 8))) }
                return
            }
            let lift = 0.32
            var paths: [Int: Path] = [:]
            for (c, e) in cols.enumerated() {
                let v = rbEntry(e)
                let hh = max(0.5, CGFloat(v.h) / 31 * half)
                paths[(v.r * 8 + v.g) * 8 + v.b, default: Path()]
                    .addRect(CGRect(x: CGFloat(c) * w, y: mid - hh, width: w + 0.2, height: hh * 2))
            }
            for (k, p) in paths {
                let r = Double(k / 64) / 7, g = Double((k / 8) % 8) / 7, b = Double(k % 8) / 7
                gc.fill(p, with: .color(Color(red: lift + (1 - lift) * r, green: lift + (1 - lift) * g, blue: lift + (1 - lift) * b)))
            }
        }
        .task(id: track.anlz) {
            guard let p = track.anlz else { cols = nil; return }
            cols = PreviewCache.shared.cached(p)
            if cols == nil { cols = await PreviewCache.shared.load(p) }
        }
    }
}
