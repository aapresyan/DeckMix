import AppKit
import Foundation

// MARK: - Play history

struct HistoryEntry: Codable {
    var path: String
    var title: String
    var artist: String
    var key: String
    var bpm: Double?
    var playedAt: Date
    var deck: Int
    var artwork: String?
    var album: String?
}

struct HistorySession: Codable {
    var id = UUID()
    var started = Date()
    var entries: [HistoryEntry] = []
}

extension Library {
    static var historyFile: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeckMix", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }

    static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    func isPlayed(_ t: Track) -> Bool { playedPaths.contains(Library.key(t.url)) }

    func loadHistory() {
        if let data = try? Data(contentsOf: Library.historyFile) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            history = (try? dec.decode([HistorySession].self, from: data)) ?? []
        }
        let root = PlaylistNode(name: "History", children: [], icon: "clock.arrow.circlepath")
        let current = PlaylistNode(name: "This session", icon: "play.circle")
        sessionNode = current
        let df = DateFormatter()
        df.dateFormat = "EEE d MMM yyyy, HH:mm"
        let past = history.sorted { $0.started > $1.started }.map { s in
            PlaylistNode(name: "\(df.string(from: s.started)) · \(s.entries.count)",
                         tracks: s.entries.map(track(from:)), icon: "clock")
        }
        root.children = [current] + past
        historyRoot = root
        roots.removeAll { $0.name == "History" && $0.sourcePath == nil }
        roots.append(root)
    }

    private func track(from e: HistoryEntry) -> Track {
        var t = Track(url: URL(fileURLWithPath: e.path), title: e.title)
        t.artist = e.artist
        t.key = e.key
        t.bpm = e.bpm
        t.artwork = e.artwork
        t.album = e.album ?? ""
        return t
    }

    /// A deck has played this track for long enough: mark it and add it to the history.
    func markPlayed(_ t: Track, deck: Int) {
        playedPaths.insert(Library.key(t.url))
        let e = HistoryEntry(path: Library.key(t.url), title: t.title, artist: t.artist, key: t.key,
                             bpm: t.bpm, playedAt: Date(), deck: deck, artwork: t.artwork, album: t.album)
        session.entries.append(e)
        sessionNode?.tracks.append(track(from: e))
        saveHistory()
    }

    func saveHistory() {
        var all = history.filter { $0.id != session.id }
        if !session.entries.isEmpty { all.append(session) }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(all) { try? data.write(to: Library.historyFile, options: .atomic) }
    }

    func keepHistoryLast() {
        guard let h = historyRoot, let i = roots.firstIndex(where: { $0.id == h.id }), i != roots.count - 1 else { return }
        roots.append(roots.remove(at: i))
    }
}

// MARK: - rekordbox USB sticks

extension Library {
    func watchVolumes() {
        let nc = NSWorkspace.shared.notificationCenter
        volumeObservers.append(nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] n in
            if let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { self?.loadUSB(url) }
        })
        volumeObservers.append(nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] n in
            if let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { self?.removeUSB(url) }
        })
        for v in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [] {
            loadUSB(v)
        }
    }

    func loadUSB(_ volume: URL) {
        let fm = FileManager.default
        let rb = volume.appendingPathComponent("PIONEER/rekordbox")
        guard fm.fileExists(atPath: rb.path) else { return }
        let name = volume.lastPathComponent
        guard fm.fileExists(atPath: rb.appendingPathComponent("exportLibrary.db").path) else {
            status = "USB \(name): only an old export.pdb — export it again from rekordbox 6.8 or newer"
            return
        }
        let safe = name.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let out = Library.deckmixDir.appendingPathComponent("usb/\(safe).xml")
        status = "Reading USB \(name)…"
        runTool(Library.deckmixDir.appendingPathComponent("tools/usb_export.py"), [volume.path, out.path]) { ok, line in
            guard ok else { self.status = "Could not read USB \(name): \(line)"; return }
            self.removeUSB(volume)
            self.importSource(out, remember: false)
            if let node = self.roots.first(where: { $0.sourcePath == out.standardizedFileURL.path }) {
                node.name = "USB · \(name)"
                node.icon = "externaldrive"
                self.usbNodes[volume.standardizedFileURL.path] = node.id
                self.status = "USB \(name): \(node.tracks.count) tracks"
            }
        }
    }

    func removeUSB(_ volume: URL) {
        guard let id = usbNodes.removeValue(forKey: volume.standardizedFileURL.path) else { return }
        roots.removeAll { $0.id == id }
        if selectedNode == nil { selectedNodeID = roots.first?.id }
    }
}
