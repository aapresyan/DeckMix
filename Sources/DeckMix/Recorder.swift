import Foundation

/// Records the set to a WAV file (24-bit stereo). The audio thread only drops samples into a ring buffer; a
/// background queue writes them to disk. The file's header is brought up to date every few seconds, so even
/// after a crash the recording plays up to that point.
final class Recorder {
    private static let capacity = 1 << 20                     // frames (over 20 s)
    private let ring = UnsafeMutablePointer<Float>.allocate(capacity: 2 * Recorder.capacity)
    private let on = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    private let written = UnsafeMutablePointer<Int>.allocate(capacity: 1)     // frames, only grows; audio thread
    private var first = 0                                     // where this recording starts
    private var read = 0                                      // frames taken out; writer queue
    private let queue = DispatchQueue(label: "DeckMix recorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var file: FileHandle?
    private var bytes = 0, sinceHeader = 0, rate = 44_100, part = 1
    private var base: URL?                                    // file name without the part number and extension
    private(set) var url: URL?
    /// Called on the main thread when writing fails (disk full, drive unplugged).
    var onError: ((String) -> Void)?
    /// A WAV file can't pass 4 GB (over 4 hours): then a second part is started.
    private static let maxBytes = 4_000_000_000

    init() {
        ring.initialize(repeating: 0, count: 2 * Self.capacity)
        on.initialize(to: false); written.initialize(to: 0)
    }

    static var folder: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("DeckMix Recordings", isDirectory: true)
    }

    // MARK: audio thread

    @inline(__always) var isOn: Bool { on.pointee }
    @inline(__always) func push(_ l: Double, _ r: Double) {
        let w = written.pointee, i = (w & (Self.capacity - 1)) * 2
        ring[i] = Float(l); ring[i + 1] = Float(r)
        written.pointee = w + 1
    }

    // MARK: main thread

    func start(sampleRate: Double, folder: URL = Recorder.folder) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        base = folder.appendingPathComponent("DeckMix \(f.string(from: Date()))")
        try queue.sync {
            rate = Int(sampleRate); part = 1
            try open()
            read = written.pointee
            first = read
        }
        on.pointee = true
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.drain(all: false) }
        t.resume()
        timer = t
    }

    /// Finishes the file and returns it.
    @discardableResult func stop() -> URL? {
        guard timer != nil else { return nil }
        on.pointee = false
        timer?.cancel(); timer = nil
        usleep(30_000)                                        // the audio block that was running
        queue.sync { drain(all: true); close() }
        return url
    }

    /// Seconds in the current recording.
    var seconds: Double { Double(written.pointee - first) / Double(rate) }

    // MARK: writer queue

    private func open() throws {
        guard let base else { return }
        let u = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + (part > 1 ? " part \(part)" : "") + ".wav")
        guard FileManager.default.createFile(atPath: u.path, contents: header(0)) else {
            throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create \(u.lastPathComponent) in \(u.deletingLastPathComponent().path)"])
        }
        let h = try FileHandle(forWritingTo: u)
        try h.seekToEnd()
        file = h; url = u; bytes = 0; sinceHeader = 0
    }

    private func close() {
        guard let h = file else { return }
        do { try writeHeader(h); try h.synchronize(); try h.close() } catch { fail(error) }
        file = nil
    }

    private func writeHeader(_ h: FileHandle) throws {
        try h.seek(toOffset: 0)
        try h.write(contentsOf: header(bytes))
        try h.seekToEnd()
        sinceHeader = 0
    }

    private func drain(all: Bool) {
        guard file != nil else { return }
        // while running stay a little behind the audio thread, so its last samples are surely in memory
        let end = written.pointee - (all ? 0 : 1024)
        if end - read > Self.capacity - 4096 { read = end - Self.capacity / 2 }    // disk stalled for 20 s: skip what is lost
        while read < end {
            let n = min(end - read, 16_384)
            var data = Data(count: n * 6)
            data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                let o = p.bindMemory(to: UInt8.self)
                var k = 0
                for f in 0..<n {
                    let i = ((read + f) & (Self.capacity - 1)) * 2
                    for c in 0..<2 {
                        let v = Int32(max(-1, min(1, ring[i + c])) * 8_388_607)
                        o[k] = UInt8(truncatingIfNeeded: v); o[k + 1] = UInt8(truncatingIfNeeded: v >> 8); o[k + 2] = UInt8(truncatingIfNeeded: v >> 16)
                        k += 3
                    }
                }
            }
            do {
                guard let h = file else { return }
                try h.write(contentsOf: data)
                read += n; bytes += data.count; sinceHeader += data.count
                if sinceHeader > rate * 6 * 3 { try writeHeader(h) }
                if bytes >= Self.maxBytes { close(); part += 1; try open() }
            } catch { fail(error); return }
        }
    }

    private func fail(_ error: Error) {
        on.pointee = false
        try? file?.close()
        file = nil
        DispatchQueue.main.async { self.onError?(error.localizedDescription) }
    }

    private func header(_ dataBytes: Int) -> Data {
        var d = Data()
        func s(_ t: String) { d.append(contentsOf: t.utf8) }
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        s("RIFF"); u32(36 + dataBytes); s("WAVE")
        s("fmt "); u32(16); u16(1); u16(2); u32(rate); u32(rate * 6); u16(6); u16(24)
        s("data"); u32(dataBytes)
        return d
    }
}
