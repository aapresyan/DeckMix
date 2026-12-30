import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers

struct Track: Identifiable, Hashable {
    let id = UUID()
    var url: URL
    var title: String
    var artist = ""
    var album = ""
    var genre = ""
    var key = ""
    var bpm: Double?
    var firstBeat: Double?          // seconds (rekordbox beat grid)
    var duration: Double = 0
    var memoryCue: Double?
    var hotCues: [Int: Double] = [:]
    var fromRekordbox = false
    var artwork: String?            // image file (rekordbox / USB artwork)
    var anlz: String?               // rekordbox analysis file (.EXT) with the RGB waveform

    var bpmText: String { bpm.map { String(format: "%.2f", $0) } ?? "" }
    var timeText: String { duration > 0 ? Track.clock(duration) : "" }
    static func clock(_ s: Double) -> String {
        let t = max(0, Int(s.rounded(.down)))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

@Observable final class PlaylistNode: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var tracks: [Track]
    var children: [PlaylistNode]?
    var icon: String
    var sourcePath: String?          // set on top-level imported nodes

    init(name: String, tracks: [Track] = [], children: [PlaylistNode]? = nil, icon: String = "music.note.list") {
        self.name = name; self.tracks = tracks; self.children = children; self.icon = icon
    }
    static func == (a: PlaylistNode, b: PlaylistNode) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    func flattened() -> [PlaylistNode] { [self] + (children ?? []).flatMap { $0.flattened() } }
}

enum SortKey: String { case title, artist, album, bpm, key, time, genre }

/// What one browser panel shows: the open playlist, the selected track, search and sorting.
/// With two controllers each has its own; the library behind them is the same.
@Observable final class Browser {
    @ObservationIgnored unowned let lib: Library
    init(_ lib: Library) { self.lib = lib }

    var selectedNodeID: PlaylistNode.ID?
    var selectedTrackID: Track.ID?
    var search = ""
    var sortKey: SortKey?
    var ascending = true
    var browseOnPlaylists = false
    var expanded: Set<PlaylistNode.ID> = []
    /// Bumped when the browse knob moves, so the lists scroll to the selection.
    var browseTick = 0
    var browseNodeTick = 0

    var selectedNode: PlaylistNode? {
        guard let id = selectedNodeID else { return nil }
        return lib.roots.flatMap { $0.flattened() }.first { $0.id == id }
    }

    var visibleTracks: [Track] {
        guard let node = selectedNode else { return [] }
        var list = lib.tracks(of: node)
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            list = list.filter {
                $0.title.lowercased().contains(q) || $0.artist.lowercased().contains(q) ||
                $0.genre.lowercased().contains(q) || $0.album.lowercased().contains(q) || $0.key.lowercased() == q || $0.bpmText.hasPrefix(q)
            }
        }
        if let k = sortKey {
            list.sort { a, b in
                let r: Bool
                switch k {
                case .title: r = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                case .artist: r = a.artist.localizedCaseInsensitiveCompare(b.artist) == .orderedAscending
                case .album: r = a.album.localizedCaseInsensitiveCompare(b.album) == .orderedAscending
                case .bpm: r = (a.bpm ?? 0) < (b.bpm ?? 0)
                case .key: r = a.key < b.key
                case .time: r = a.duration < b.duration
                case .genre: r = a.genre.localizedCaseInsensitiveCompare(b.genre) == .orderedAscending
                }
                return ascending ? r : !r
            }
        }
        return list
    }

    var selectedTrack: Track? {
        guard let id = selectedTrackID, let node = selectedNode else { return nil }
        return lib.tracks(of: node).first { $0.id == id }
    }

    func setSort(_ k: SortKey) {
        if sortKey == k { ascending.toggle() } else { sortKey = k; ascending = true }
    }

    // MARK: browse knob

    /// Tree rows as they are shown (children only of expanded folders).
    var visibleNodes: [PlaylistNode] {
        var out: [PlaylistNode] = []
        func walk(_ n: PlaylistNode) {
            out.append(n)
            if expanded.contains(n.id) { n.children?.forEach(walk) }
        }
        lib.roots.forEach(walk)
        return out
    }

    /// Opens a playlist (unfolding the folders above it) and selects the track in it.
    func reveal(_ t: Track, in node: PlaylistNode) {
        var up = lib.parent(of: node.id)
        while let p = up { expanded.insert(p.id); up = lib.parent(of: p.id) }
        selectedNodeID = node.id
        let path = t.url.path
        DispatchQueue.main.async {
            self.search = ""
            self.selectedTrackID = node.tracks.first { $0.url.path == path }?.id
            self.browseOnPlaylists = false
            self.browseNodeTick += 1
            self.browseTick += 1
        }
    }

    func browse(_ delta: Int) {
        if browseOnPlaylists {
            let all = visibleNodes
            guard !all.isEmpty else { return }
            let i = all.firstIndex { $0.id == selectedNodeID } ?? -1
            let j = min(max(0, i + delta), all.count - 1)
            selectedNodeID = all[j].id
            selectedTrackID = nil
            browseNodeTick += 1
        } else {
            let list = visibleTracks
            guard !list.isEmpty else { return }
            let i = list.firstIndex { $0.id == selectedTrackID } ?? -1
            let j = min(max(0, i + delta), list.count - 1)
            selectedTrackID = list[j].id
            browseTick += 1
        }
    }

    /// Browse knob click: on a closed folder, go in; on an open folder, close it;
    /// on a playlist, go to its tracks; in the tracks, go back to the playlists.
    func browsePress() {
        if !browseOnPlaylists {
            browseOnPlaylists = true
            browseNodeTick += 1
            return
        }
        guard let node = selectedNode ?? visibleNodes.first else { return }
        if let kids = node.children {
            if expanded.contains(node.id) {
                collapse(node)
            } else {
                expanded.insert(node.id)
                if let first = kids.first { selectedNodeID = first.id }
            }
            browseNodeTick += 1
        } else {
            selectedNodeID = node.id
            browseOnPlaylists = false
            if selectedTrackID == nil || !visibleTracks.contains(where: { $0.id == selectedTrackID }) {
                selectedTrackID = visibleTracks.first?.id
            }
            browseTick += 1
        }
    }

    /// Shift + browse click: one level up.
    func browseBack() {
        if !browseOnPlaylists { browseOnPlaylists = true; browseNodeTick += 1; return }
        guard let id = selectedNodeID, let up = lib.parent(of: id) else { return }
        collapse(up)
        browseNodeTick += 1
    }

    private func collapse(_ node: PlaylistNode) {
        for n in node.flattened() { expanded.remove(n.id) }
        selectedNodeID = node.id
        selectedTrackID = nil
    }
}

@Observable final class Library {
    /// Browser panels: the first controller's (or the only one), and the second controller's.
    @ObservationIgnored private(set) lazy var browsers = [Browser(self), Browser(self)]
    var roots: [PlaylistNode] = []
    var status = ""
    /// Files played on a deck this session (marked in the track list).
    var playedPaths: Set<String> = []
    @ObservationIgnored var history: [HistorySession] = []
    @ObservationIgnored var session = HistorySession()
    @ObservationIgnored var historyRoot: PlaylistNode?
    @ObservationIgnored var sessionNode: PlaylistNode?
    @ObservationIgnored var usbNodes: [String: PlaylistNode.ID] = [:]   // volume path -> node
    @ObservationIgnored var volumeObservers: [NSObjectProtocol] = []
    @ObservationIgnored private let defaults = UserDefaults.standard
    static let audioExtensions: Set<String> = ["mp3", "wav", "aif", "aiff", "m4a", "aac", "flac", "alac", "mp4", "caf"]

    /// A playlist's tracks; a folder shows every track in the playlists inside it.
    func tracks(of node: PlaylistNode) -> [Track] {
        guard node.tracks.isEmpty, node.children != nil else { return node.tracks }
        var seen = Set<String>()
        var out: [Track] = []
        for n in node.flattened() where n.children == nil {
            for t in n.tracks where seen.insert(t.url.path).inserted { out.append(t) }
        }
        return out
    }

    func track(for url: URL) -> Track? {
        let path = url.standardizedFileURL.path
        for n in roots.flatMap({ $0.flattened() }) {
            if let t = n.tracks.first(where: { $0.url.standardizedFileURL.path == path }) { return t }
        }
        return nil
    }

    /// Every playlist that holds this file, with its folder path ("Folder › Playlist").
    func playlists(containing t: Track) -> [(node: PlaylistNode, path: String)] {
        let path = t.url.path
        var out: [(PlaylistNode, String)] = []
        func walk(_ n: PlaylistNode, _ prefix: String) {
            let name = prefix.isEmpty ? n.name : prefix + " › " + n.name
            if let kids = n.children { kids.forEach { walk($0, name) }; return }
            if n.tracks.contains(where: { $0.url.path == path }) { out.append((n, name)) }
        }
        roots.forEach { walk($0, "") }
        return out
    }

    func parent(of id: PlaylistNode.ID) -> PlaylistNode? {
        roots.flatMap { $0.flattened() }.first { $0.children?.contains { $0.id == id } == true }
    }

    /// Adds rekordbox's BPM, beat grid, key and cues to a track loaded from anywhere else.
    func withRekordboxData(_ t: Track) -> Track {
        if t.fromRekordbox && t.firstBeat != nil { return t }
        let path = t.url.standardizedFileURL.path
        for n in roots.flatMap({ $0.flattened() }) {
            if let r = n.tracks.first(where: { $0.fromRekordbox && $0.url.standardizedFileURL.path == path }) {
                var m = t
                m.bpm = r.bpm ?? t.bpm
                m.firstBeat = r.firstBeat ?? t.firstBeat
                if m.key.isEmpty { m.key = r.key }
                m.memoryCue = r.memoryCue ?? t.memoryCue
                if m.hotCues.isEmpty { m.hotCues = r.hotCues }
                if m.artwork == nil { m.artwork = r.artwork }
                if m.anlz == nil { m.anlz = r.anlz }
                if m.album.isEmpty { m.album = r.album }
                return m
            }
        }
        return t
    }

    // MARK: sources

    func restore() {
        let paths = defaults.stringArray(forKey: "sources") ?? []
        for p in paths where FileManager.default.fileExists(atPath: p) {
            importSource(URL(fileURLWithPath: p), remember: false)
        }
        if !defaults.bool(forKey: "didDiscover") {
            defaults.set(true, forKey: "didDiscover")
            discoverRekordboxXML()
            let demo = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music/PioneerDJ")
            if roots.isEmpty, FileManager.default.fileExists(atPath: demo.path) { importSource(demo) }
        }
        // The export of the local rekordbox library always comes first.
        let rb = rekordboxXML.standardizedFileURL.path
        if FileManager.default.fileExists(atPath: rb) && !roots.contains(where: { $0.sourcePath == rb }) {
            importSource(rekordboxXML)
        }
        if let i = roots.firstIndex(where: { $0.sourcePath == rb }), i > 0 { roots.insert(roots.remove(at: i), at: 0) }
        loadHistory()
        watchVolumes()
        if let first = roots.first { browsers.forEach { $0.selectedNodeID = first.id } }
    }

    private func remember(_ path: String) {
        var paths = defaults.stringArray(forKey: "sources") ?? []
        if !paths.contains(path) { paths.append(path); defaults.set(paths, forKey: "sources") }
    }

    // MARK: removing tracks
    // DeckMix never changes the files it imports from (rekordbox's own library least of all): removed
    // tracks are remembered here and left out each time a source is read.

    /// Files removed from every playlist.
    private var removedEverywhere: Set<String> {
        get { Set(defaults.stringArray(forKey: "removedTracks") ?? []) }
        set { defaults.set(Array(newValue), forKey: "removedTracks") }
    }
    /// Files removed from one playlist, by playlist key (source path | folder › playlist).
    private var removedFrom: [String: [String]] {
        get { defaults.dictionary(forKey: "removedFromPlaylists") as? [String: [String]] ?? [:] }
        set { defaults.set(newValue, forKey: "removedFromPlaylists") }
    }
    var hasRemovedTracks: Bool { !removedEverywhere.isEmpty || !removedFrom.isEmpty }

    private func key(of node: PlaylistNode) -> String? {
        var chain = [node]
        while let up = parent(of: chain[0].id) { chain.insert(up, at: 0) }
        guard let src = chain[0].sourcePath else { return nil }
        return src + "|" + chain.dropFirst().map(\.name).joined(separator: " › ")
    }

    private func applyRemovals(_ root: PlaylistNode) {
        let all = removedEverywhere, some = removedFrom
        guard !all.isEmpty || !some.isEmpty, let src = root.sourcePath else { return }
        func walk(_ n: PlaylistNode, _ names: [String]) {
            if let kids = n.children { kids.forEach { walk($0, names + [$0.name]) }; return }
            let gone = all.union(some[src + "|" + names.joined(separator: " › ")] ?? [])
            if !gone.isEmpty { n.tracks.removeAll { gone.contains($0.url.path) } }
        }
        walk(root, [])
    }

    /// Takes the track out of the open playlist (a folder: out of every playlist in it).
    func removeFromPlaylist(_ t: Track, in node: PlaylistNode?) {
        guard let node else { return }
        let path = t.url.path
        var map = removedFrom
        for n in node.flattened() where n.children == nil && n.tracks.contains(where: { $0.url.path == path }) {
            if let k = key(of: n) { map[k, default: []].append(path) }
            n.tracks.removeAll { $0.url.path == path }
        }
        removedFrom = map
        afterRemoving(t)
    }

    /// Takes the track out of every playlist in every library.
    func removeFromLibrary(_ t: Track) {
        let path = t.url.path
        removedEverywhere.insert(path)
        for r in roots { for n in r.flattened() { n.tracks.removeAll { $0.url.path == path } } }
        afterRemoving(t)
    }

    private func afterRemoving(_ t: Track) {
        for b in browsers {
            let list = b.visibleTracks
            if b.selectedTrackID == t.id || !list.contains(where: { $0.id == b.selectedTrackID }) {
                b.selectedTrackID = list.first?.id
            }
        }
        status = "Removed \(t.title)"
    }

    /// Brings every removed track back.
    func restoreRemovedTracks() {
        defaults.removeObject(forKey: "removedTracks")
        defaults.removeObject(forKey: "removedFromPlaylists")
        let selectedNames = browsers.map { $0.selectedNode?.name }
        for (i, r) in roots.enumerated() {
            guard let src = r.sourcePath else { continue }
            let url = URL(fileURLWithPath: src)
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: src, isDirectory: &isDir)
            let fresh: PlaylistNode? = isDir.boolValue ? importFolder(url)
                : url.pathExtension.lowercased() == "xml" ? RekordboxXML.parse(url) : importM3U(url)
            guard let fresh else { continue }
            fresh.sourcePath = src
            roots[i] = fresh
            fillMetadata(fresh)
        }
        for (b, name) in zip(browsers, selectedNames) {
            b.selectedNodeID = roots.flatMap { $0.flattened() }.first { $0.name == name }?.id ?? roots.first?.id
        }
        status = "Removed tracks are back"
    }

    /// A panel whose playlist is gone shows the first one.
    func keepSelections() {
        for b in browsers where b.selectedNode == nil { b.selectedNodeID = roots.first?.id }
    }

    func removeSource(_ node: PlaylistNode) {
        roots.removeAll { $0.id == node.id }
        if let p = node.sourcePath {
            let paths = (defaults.stringArray(forKey: "sources") ?? []).filter { $0 != p }
            defaults.set(paths, forKey: "sources")
        }
        keepSelections()
    }

    func importSource(_ url: URL, remember keep: Bool = true) {
        let path = url.standardizedFileURL.path
        if roots.contains(where: { $0.sourcePath == path }) { status = "Already in the library"; return }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        let node: PlaylistNode?
        if isDir.boolValue {
            node = importFolder(url)
        } else {
            switch url.pathExtension.lowercased() {
            case "xml": node = RekordboxXML.parse(url)
            case "m3u", "m3u8": node = importM3U(url)
            default: node = nil
            }
        }
        guard let node else { status = "Could not read \(url.lastPathComponent)"; return }
        node.sourcePath = path
        applyRemovals(node)
        roots.append(node)
        keepHistoryLast()
        if keep { remember(path) }
        let count = node.flattened().reduce(0) { $0 + $1.tracks.count }
        status = "Imported \(url.lastPathComponent): \(count) tracks"
        for b in browsers where b.selectedNodeID == nil || keep { b.selectedNodeID = node.id }
        fillMetadata(node)
    }

    /// Adds folders of music files: each becomes a playlist (subfolders included), read again at every start.
    func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.title = "Add music folders"
        panel.prompt = "Add"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { panel.urls.forEach { importSource($0) } }
    }

    func openImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import rekordbox XML, playlist or music folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.xml, .m3uPlaylist, .folder] + [UTType(filenameExtension: "m3u8")].compactMap { $0 }
        if panel.runModal() == .OK { panel.urls.forEach { importSource($0) } }
    }

    /// Looks for a rekordbox XML export (File → Export Collection in xml format) in the usual places.
    @discardableResult
    func discoverRekordboxXML() -> Int {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let dirs = ["Library/Pioneer/rekordbox", "Documents", "Desktop", "Music", "Downloads", "Music/rekordbox", "Documents/rekordbox"]
            .map { home.appendingPathComponent($0) }
        var found = 0
        for dir in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for f in items where f.pathExtension.lowercased() == "xml" {
                guard let h = FileHandle(forReadingAtPath: f.path) else { continue }
                let head = String(decoding: h.readData(ofLength: 600), as: UTF8.self)
                try? h.close()
                if head.contains("<DJ_PLAYLISTS") {
                    importSource(f); found += 1
                }
            }
        }
        status = found == 0
            ? "No rekordbox XML found. In rekordbox: File → Export Collection in xml format, then import it here."
            : "Found \(found) rekordbox XML file(s)"
        return found
    }

    /// Runs tools/rekordbox_export.py (reads a copy of rekordbox's master.db) and re-imports the result.
    static let deckmixDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("DeckMix")
    var rekordboxXML: URL { Library.deckmixDir.appendingPathComponent("rekordbox-library.xml") }

    func refreshFromRekordbox() {
        let python = Library.deckmixDir.appendingPathComponent("tools/.venv/bin/python")
        let script = Library.deckmixDir.appendingPathComponent("tools/rekordbox_export.py")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            status = "Exporter not installed (~/DeckMix/tools/.venv missing)"; return
        }
        status = "Reading rekordbox library…"
        let out = rekordboxXML
        runTool(script, [out.path]) { ok, _ in
            guard ok else { self.status = "Could not read the rekordbox library"; return }
            if let old = self.roots.first(where: { $0.sourcePath == out.standardizedFileURL.path }) {
                self.roots.removeAll { $0.id == old.id }
            }
            self.importSource(out)
        }
    }

    /// Runs a script from ~/DeckMix/tools with its own Python; `done` gets the last output line.
    func runTool(_ script: URL, _ args: [String], done: @escaping (Bool, String) -> Void) {
        let python = Library.deckmixDir.appendingPathComponent("tools/.venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            done(false, "Exporter not installed (~/DeckMix/tools/.venv missing)"); return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = python
            p.arguments = ["-I", script.path] + args
            p.currentDirectoryURL = FileManager.default.temporaryDirectory
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            var ok = false
            var text = ""
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                ok = p.terminationStatus == 0
                text = String(decoding: data, as: UTF8.self)
                    .split(separator: "\n").last.map(String.init) ?? ""
            }
            DispatchQueue.main.async { done(ok, text) }
        }
    }

    // MARK: m3u / folders

    func importM3U(_ url: URL) -> PlaylistNode? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) ?? String(contentsOf: url, encoding: .isoLatin1) else { return nil }
        let base = url.deletingLastPathComponent()
        var tracks: [Track] = []
        var pendingTitle: String?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF") {
                if let comma = line.firstIndex(of: ",") { pendingTitle = String(line[line.index(after: comma)...]) }
                continue
            }
            if line.hasPrefix("#") { continue }
            let u: URL
            if line.hasPrefix("file://"), let fu = URL(string: line) { u = fu }
            else if line.hasPrefix("/") { u = URL(fileURLWithPath: line) }
            else { u = base.appendingPathComponent(line) }
            var t = Track(url: u, title: u.deletingPathExtension().lastPathComponent)
            if let pt = pendingTitle {
                let parts = pt.components(separatedBy: " - ")
                if parts.count >= 2 { t.artist = parts[0]; t.title = parts.dropFirst().joined(separator: " - ") } else { t.title = pt }
            }
            pendingTitle = nil
            tracks.append(t)
        }
        return PlaylistNode(name: url.deletingPathExtension().lastPathComponent, tracks: tracks, icon: "music.note.list")
    }

    func importFolder(_ url: URL) -> PlaylistNode? {
        var tracks: [Track] = []
        let fm = FileManager.default
        guard let e = fm.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        for case let f as URL in e where Library.audioExtensions.contains(f.pathExtension.lowercased()) {
            tracks.append(Track(url: f, title: f.deletingPathExtension().lastPathComponent))
            if tracks.count > 20_000 { break }
        }
        tracks.sort { $0.url.path < $1.url.path }
        return PlaylistNode(name: url.lastPathComponent, tracks: tracks, icon: "folder")
    }

    /// Reads title/artist/duration for tracks that came without them (folders, m3u).
    private func fillMetadata(_ root: PlaylistNode) {
        let nodes = root.flattened().filter { $0.tracks.contains { !$0.fromRekordbox } }
        guard !nodes.isEmpty else { return }
        Task.detached(priority: .utility) {
            for node in nodes {
                let tracks = await MainActor.run { node.tracks }
                var out = tracks
                for i in out.indices where !out[i].fromRekordbox {
                    let asset = AVURLAsset(url: out[i].url)
                    if let d = try? await asset.load(.duration) { out[i].duration = d.seconds.isFinite ? d.seconds : 0 }
                    if let md = try? await asset.load(.commonMetadata) {
                        for item in md {
                            guard let key = item.commonKey, let v = try? await item.load(.stringValue), !v.isEmpty else { continue }
                            switch key {
                            case .commonKeyTitle: out[i].title = v
                            case .commonKeyArtist: out[i].artist = v
                            case .commonKeyAlbumName: out[i].album = v
                            case .commonKeyType: out[i].genre = v
                            default: break
                            }
                        }
                    }
                }
                let result = out
                await MainActor.run {
                    // keep ids so the selection survives
                    var merged = node.tracks
                    for i in merged.indices {
                        if let r = result.first(where: { $0.id == merged[i].id }) { merged[i] = r }
                    }
                    node.tracks = merged
                }
            }
        }
    }
}

// MARK: - rekordbox XML

/// Parses rekordbox's XML export: the COLLECTION (tracks with BPM, beat grid, key, cues)
/// and the PLAYLISTS tree.
final class RekordboxXML: NSObject, XMLParserDelegate {
    private var tracksByID: [String: Track] = [:]
    private var tracksByLocation: [String: Track] = [:]
    private var current: Track?
    private var currentID = ""
    private var inCollection = false
    private var nodeStack: [(PlaylistNode, keyType: String)] = []
    private var rootPlaylists: PlaylistNode?
    private var collectionOrder: [String] = []

    static func parse(_ url: URL) -> PlaylistNode? {
        guard let p = XMLParser(contentsOf: url) else { return nil }
        let d = RekordboxXML()
        p.delegate = d
        guard p.parse() else { return nil }
        let collection = PlaylistNode(name: "Collection", tracks: d.collectionOrder.compactMap { d.tracksByID[$0] }, icon: "square.stack")
        var children = [collection]
        if let pl = d.rootPlaylists { children.append(contentsOf: pl.children ?? []) }
        let root = PlaylistNode(name: "rekordbox · \(url.deletingPathExtension().lastPathComponent)", tracks: collection.tracks,
                                children: children, icon: "opticaldisc")
        return root
    }

    static func location(_ s: String) -> URL? {
        if let u = URL(string: s), u.isFileURL { return URL(fileURLWithPath: u.path) }
        return nil
    }

    func parser(_ parser: XMLParser, didStartElement el: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        switch el {
        case "COLLECTION":
            inCollection = true
        case "TRACK" where inCollection:
            guard let loc = a["Location"], let url = RekordboxXML.location(loc) else { current = nil; return }
            var t = Track(url: url, title: a["Name"] ?? url.deletingPathExtension().lastPathComponent)
            t.artist = a["Artist"] ?? ""
            t.album = a["Album"] ?? ""
            t.genre = a["Genre"] ?? ""
            t.key = a["Tonality"] ?? ""
            t.duration = Double(a["TotalTime"] ?? "") ?? 0
            if let b = Double(a["AverageBpm"] ?? ""), b > 0 { t.bpm = b }
            t.fromRekordbox = true
            t.artwork = a["Artwork"]
            t.anlz = a["Anlz"]
            currentID = a["TrackID"] ?? UUID().uuidString
            current = t
        case "TEMPO" where inCollection:
            if current?.firstBeat == nil, let start = Double(a["Inizio"] ?? "") {
                current?.firstBeat = start
                if let b = Double(a["Bpm"] ?? ""), b > 0, current?.bpm == nil { current?.bpm = b }
            }
        case "POSITION_MARK" where inCollection:
            guard let start = Double(a["Start"] ?? ""), let num = Int(a["Num"] ?? "") else { return }
            if num < 0 { if current?.memoryCue == nil { current?.memoryCue = start } }
            else if num < 8 { current?.hotCues[num] = start }
        case "NODE":
            let name = a["Name"] ?? ""
            let isFolder = a["Type"] == "0"
            let node = PlaylistNode(name: name, children: isFolder ? [] : nil, icon: isFolder ? "folder" : "music.note.list")
            if let parent = nodeStack.last?.0 {
                parent.children = (parent.children ?? []) + [node]
            } else {
                rootPlaylists = node
            }
            nodeStack.append((node, keyType: a["KeyType"] ?? "0"))
        case "TRACK" where !nodeStack.isEmpty:
            guard let key = a["Key"], let top = nodeStack.last else { return }
            let t = top.keyType == "1" ? RekordboxXML.location(key).flatMap { tracksByLocation[$0.path] } : tracksByID[key]
            if let t { top.0.tracks.append(t) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName: String?) {
        switch el {
        case "COLLECTION": inCollection = false
        case "TRACK" where inCollection:
            if let t = current {
                tracksByID[currentID] = t
                tracksByLocation[t.url.path] = t
                collectionOrder.append(currentID)
            }
            current = nil
        case "NODE":
            _ = nodeStack.popLast()
        default: break
        }
    }
}
