import SwiftUI
import AVFoundation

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

extension PreviewCache {
    /// Four at a time, newest request first: the rows on screen now fill before ones scrolled past.
    private final class Jobs: @unchecked Sendable {
        private var stack: [() -> Void] = []
        private var running = 0
        private let lock = NSLock()
        private let workers = DispatchQueue(label: "DeckMix.previews.audio", qos: .utility, attributes: .concurrent)
        func add(_ job: @escaping () -> Void) {
            lock.lock(); stack.append(job); lock.unlock()
            pump()
        }
        private func pump() {
            lock.lock()
            guard running < 4, let job = stack.popLast() else { lock.unlock(); return }
            running += 1
            lock.unlock()
            workers.async {
                job()
                self.lock.lock(); self.running -= 1; self.lock.unlock()
                self.pump()
            }
        }
    }
    private static let jobs = Jobs()
    private static let cacheDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeckMix/previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Preview made from the audio file itself, in the same packed layout as rekordbox's
    /// (red = lows, green = mids, blue = highs). Kept on disk, so each file is read only once.
    /// Rows scrolled away before their turn are skipped.
    func loadAudio(_ url: URL, wanted isWanted: @escaping @Sendable () -> Bool = { true }) async -> [UInt16]? {
        let key = "audio:" + url.path
        if let c = cached(key) { return c }
        let wanted = WantedFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                Self.jobs.add {
                    if let c = self.cached(key) { cont.resume(returning: c); return }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    let file = Self.cacheDir.appendingPathComponent(Self.fnv("\(url.path)|\(size)|\(mtime)") + ".bin")
                    if let d = try? Data(contentsOf: file), d.count == Self.columns * 2 {
                        let c = d.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
                        self.store(key, c); cont.resume(returning: c); return
                    }
                    guard wanted.on, isWanted(), attrs != nil, let c = Self.fromAudio(url) else { cont.resume(returning: nil); return }
                    try? c.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: file)
                    self.store(key, c)
                    cont.resume(returning: c)
                }
            }
        } onCancel: { wanted.on = false }
    }

    fileprivate func store(_ key: String, _ c: [UInt16]) { cache.setObject(Box(c), forKey: key as NSString) }

    private final class WantedFlag: @unchecked Sendable { var on = true }

    private static func fnv(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    private static func fromAudio(_ url: URL) -> [UInt16]? {
        guard let f = try? AVAudioFile(forReading: url), f.length > 0 else { return nil }
        let fmt = f.processingFormat, sr = fmt.sampleRate, chans = Int(fmt.channelCount)
        let n = columns
        let total = Double(f.length)
        var lo = [Float](repeating: 0, count: n), mi = [Float](repeating: 0, count: n), hi = [Float](repeating: 0, count: n)
        var level = [Double](repeating: 0, count: n), cnt = [Int](repeating: 0, count: n)
        let aLow = Float(exp(-2 * Double.pi * 200 / sr)), aMid = Float(exp(-2 * Double.pi * 2500 / sr))
        var lp1: Float = 0, lp2: Float = 0
        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 65_536) else { return nil }
        var pos = 0
        while true {
            do { try f.read(into: pcm, frameCount: 65_536) } catch { break }
            let got = Int(pcm.frameLength)
            guard got > 0, let d = pcm.floatChannelData else { break }
            let L = d[0], R = d[chans > 1 ? 1 : 0]
            for j in 0..<got {
                let x = 0.5 * (L[j] + R[j])
                lp1 = x + (lp1 - x) * aLow
                lp2 = x + (lp2 - x) * aMid
                let c = min(n - 1, Int(Double(pos + j) / total * Double(n)))
                lo[c] = max(lo[c], abs(lp1)); mi[c] = max(mi[c], abs(lp2 - lp1)); hi[c] = max(hi[c], abs(x - lp2))
                level[c] += Double(x * x); cnt[c] += 1
            }
            pos += got
        }
        guard pos > 0 else { return nil }
        let mL = max(1e-6, lo.max() ?? 0), mM = max(1e-6, mi.max() ?? 0), mH = max(1e-6, hi.max() ?? 0)
        for c in 0..<n { level[c] = (level[c] / Double(max(1, cnt[c]))).squareRoot() }
        let top = max(1e-9, level.max() ?? 0)
        var out = [UInt16](repeating: 0, count: n)
        for c in 0..<n {
            let r = UInt16(min(7, (lo[c] / mL * 7).rounded()))
            let g = UInt16(min(7, (mi[c] / mM * 7).rounded()))
            let b = UInt16(min(7, (hi[c] / mH * 7).rounded()))
            let h = UInt16(min(31, (level[c] / top * 31).rounded()))
            out[c] = r << 13 | g << 10 | b << 7 | h << 2
        }
        return out
    }
}

/// Finished previews, shared by every row. A row asks when it shows and draws whatever is here, so a
/// result always reaches the rows showing that track. (Before, each row waited for its own answer; when
/// the list reused or refreshed a row its wait was dropped and the row stayed blank until it showed again.)
@Observable final class PreviewStore: @unchecked Sendable {
    static let shared = PreviewStore()
    private(set) var cols: [String: [UInt16]] = [:]       // [] = no preview possible
    @ObservationIgnored private var inflight = Set<String>()
    @ObservationIgnored private var shownCount: [String: Int] = [:]
    @ObservationIgnored private let lock = NSLock()

    static func key(_ t: Track) -> String { t.anlz ?? t.url.path }

    func appeared(_ t: Track) {
        let k = Self.key(t)
        lock.lock(); shownCount[k, default: 0] += 1; lock.unlock()
        guard cols[k] == nil, !inflight.contains(k) else { return }
        inflight.insert(k)
        let anlz = t.anlz, url = t.url
        Task.detached(priority: .utility) {
            var c: [UInt16]? = nil
            if let p = anlz { c = await PreviewCache.shared.load(p) }
            // no rekordbox analysis (e.g. a library exported from rekordbox as XML): made from the audio,
            // skipped if the row has scrolled away before its turn
            if c == nil { c = await PreviewCache.shared.loadAudio(url, wanted: { self.isShown(k) }) }
            let result = c
            await MainActor.run {
                self.inflight.remove(k)
                if let result { self.cols[k] = result }
                else if !self.isShown(k) { /* skipped: asked again when it shows */ }
                else { self.cols[k] = [] }
            }
        }
    }

    func disappeared(_ t: Track) {
        let k = Self.key(t)
        lock.lock(); shownCount[k, default: 1] -= 1; lock.unlock()
    }

    private func isShown(_ k: String) -> Bool { lock.lock(); defer { lock.unlock() }; return shownCount[k, default: 0] > 0 }
}

struct WavePreview: View {
    @Environment(AppModel.self) private var app
    let track: Track

    var body: some View {
        let wc = app.waveColor
        let cols = PreviewStore.shared.cols[PreviewStore.key(track)]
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
        .onAppear { PreviewStore.shared.appeared(track) }
        .onDisappear { PreviewStore.shared.disappeared(track) }
    }
}
