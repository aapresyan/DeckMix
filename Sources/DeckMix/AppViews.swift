import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 6) {
            TopBar()
            VSection(title: "DECKS", power: nil) {
                VStack(spacing: app.deckCount == 4 ? 3 : V.padding) {
                    ForEach(app.decks, id: \.index) { d in VWell { ZoomWaveform(deck: d) } }
                }
            }
            .frame(height: 176)
            HStack(spacing: 6) {
                // 4 decks: each side shows the deck the controller's side plays now (1 or 3, 2 or 4)
                DeckPanel(deck: app.allDecks[app.side[0]])
                MixerPanel(app: app)
                DeckPanel(deck: app.allDecks[app.side[1]])
            }
            .frame(height: DeckPanel.height)   // as tall as the deck controls (a fixed height: measuring it on every change made the app lag)
            LibraryView()
                .frame(minHeight: 180)
        }
        .padding(V.padding)
        .background(V.background)
        .foregroundStyle(V.bodyText)
        .font(V.font(12))
        .tint(app.accent.color)
        .id("\(app.accent.rawValue)-\(app.glow)")   // redraw everything in the new main colour / glow
        .onReceive(NotificationCenter.default.publisher(for: .loadURL)) { n in
            if let (url, deck) = n.object as? (URL, Int) { app.load(url: url, to: deck) }
        }
    }
}

struct TopBar: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle().fill(app.controllerName != nil ? V.green : V.red).frame(width: 7, height: 7)
                Text(app.controllerName.map { "\($0) connected" } ?? "Controller not connected")
                    .font(V.font(11)).foregroundStyle(V.iconOff)
            }
            .help(app.lastMIDI.isEmpty ? "" : "Last MIDI message: \(app.lastMIDI)")
            Spacer()
            FilterControls()
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            ReverbButton()
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            // master level and MASTER volume, next to the settings
            HMasterMeter(left: { app.engine.master.pointee.meterL }, right: { app.engine.master.pointee.meterR })
            VKnob(value: Bindable(app.mixer).master, label: "MASTER", size: 22, defaultValue: 0.8,
                  readout: "\(Int(app.mixer.master * 100))%", pill: false, showName: false)
                .help("Master volume: \(Int(app.mixer.master * 100))%")
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            if let e = app.audioError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(V.amber).help(e)
            }
            WaveColorPicker()
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            Menu {
                ForEach(WaveStyle.allCases, id: \.self) { st in
                    Button {
                        app.waveStyle = st
                    } label: {
                        if app.waveStyle == st { Label(st.rawValue, systemImage: "checkmark") } else { Text(st.rawValue) }
                    }
                }
            } label: {
                Image(systemName: "waveform").foregroundStyle(.white)
            }
            .help("Waveform style: \(app.waveStyle.rawValue)")
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            Menu {
                ForEach([2, 4], id: \.self) { n in
                    Button {
                        app.deckCount = n
                    } label: {
                        if app.deckCount == n { Label("\(n) Decks", systemImage: "checkmark") } else { Text("\(n) Decks") }
                    }
                }
            } label: {
                Text("\(app.deckCount) DECKS").font(V.font(11)).foregroundStyle(.white)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("2 or 4 decks. With 4, each side of the controller plays one of two decks: switch with the 1 / 3 and 2 / 4 keys on the deck panels.")
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            Menu {
                ForEach([("Low", 0.25), ("Medium", 0.5), ("High", 1.0)], id: \.1) { item in
                    Button {
                        app.jogScale = item.1
                    } label: {
                        if abs(app.jogScale - item.1) < 0.001 { Label(item.0, systemImage: "checkmark") } else { Text(item.0) }
                    }
                }
            } label: {
                Image(systemName: "dial.low").foregroundStyle(.white)
            }
            .help("Jog wheel sensitivity")
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            Menu {
                ForEach(AppModel.zoomSteps, id: \.self) { sec in
                    Button {
                        app.zoomSeconds = sec
                    } label: {
                        if app.zoomSeconds == sec { Label("\(Int(sec)) seconds", systemImage: "checkmark") } else { Text("\(Int(sec)) seconds") }
                    }
                }
            } label: {
                Image(systemName: "plus.magnifyingglass").foregroundStyle(.white)
            }
            .help("Waveform zoom: \(Int(app.zoomSeconds)) seconds across (− / + keys)")
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            Button { app.glow.toggle() } label: {
                Image(systemName: app.glow ? "lightbulb.fill" : "lightbulb").foregroundStyle(.white)
            }
            .help(app.glow ? "Button glow: on" : "Button glow: off")
            Rectangle().fill(V.labelBg).frame(width: 1, height: 14)
            Menu {
                ForEach(app.audioDevices) { d in
                    Button {
                        app.chooseOutput(d)
                    } label: {
                        if d.id == app.outputDevice?.id { Label("\(d.name) (\(d.outputChannels) ch)", systemImage: "checkmark") }
                        else { Text("\(d.name) (\(d.outputChannels) ch)") }
                    }
                }
            } label: {
                Image(systemName: "speaker.wave.2").foregroundStyle(.white)
            }
            .help("Audio output: \(app.outputDevice?.name ?? "none")")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .font(.system(size: 13))
        .padding(.horizontal, 8)
        .frame(height: 30)
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var app
    enum Pane { case playlists, tracks, search }
    @FocusState private var focus: Pane?
    @AppStorage("playlistWidth") private var playlistWidth = 240.0
    @State private var splitStart: Double?

    var body: some View {
        @Bindable var lib = app.library
        VSection(title: "BROWSER", power: nil) {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Text("PLAYLISTS").font(V.font(10))
                        .foregroundStyle(lib.browseOnPlaylists ? V.primary : V.iconOff)
                    Spacer()
                    Menu {
                        Button("Add Music Folder…") { lib.openFolderPanel() }
                        Button("Import rekordbox XML / playlist / folder…") { lib.openImportPanel() }
                        Button("Re-read rekordbox library") { lib.refreshFromRekordbox() }
                        Button("Find rekordbox XML") { lib.discoverRekordboxXML() }
                        Divider()
                        Button("Restore removed tracks") { lib.restoreRemovedTracks() }
                            .disabled(!lib.hasRemovedTracks)
                    } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).fixedSize()
                }
                .padding(.horizontal, 10).frame(height: 26)
                .padding(.bottom, 6)
                ScrollViewReader { proxy in
                    List(selection: $lib.selectedNodeID) {
                        ForEach(lib.roots) { NodeRow(node: $0, lib: lib) }
                    }
                    .focused($focus, equals: .playlists)
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .background(V.popupBg)
                    .clipShape(RoundedRectangle(cornerRadius: V.rounding))
                    .onChange(of: lib.browseNodeTick) { _, _ in
                        DispatchQueue.main.async { if let id = lib.selectedNodeID { proxy.scrollTo(id) } }
                    }
                }
            }
            .frame(width: CGFloat(playlistWidth))
            // gap between the two lists, the same as between the other boxes; drag it to resize
            Color.clear.frame(width: 6)
                .contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        if splitStart == nil { splitStart = playlistWidth }
                        playlistWidth = min(420, max(160, splitStart! + Double(g.translation.width)))
                    }
                    .onEnded { _ in splitStart = nil })

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("TRACKS").font(V.font(10))
                        .foregroundStyle(lib.browseOnPlaylists ? V.iconOff : V.primary)
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").foregroundStyle(V.iconOff)
                        TextField("Search in \(lib.selectedNode?.name ?? "library")", text: $lib.search)
                            .textFieldStyle(.plain)
                            .focused($focus, equals: .search)
                            .onExitCommand { lib.search = ""; focus = lib.browseOnPlaylists ? .playlists : .tracks }
                        if !lib.search.isEmpty {
                            Button { lib.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(V.iconOff) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 7).frame(width: 260, height: 22)
                    .background(RoundedRectangle(cornerRadius: V.rounding).fill(V.textComponentBg))
                    .overlay(RoundedRectangle(cornerRadius: V.rounding).stroke(focus == .search ? V.primary : .clear))
                    Button("") { focus = .search }.keyboardShortcut("f").opacity(0).frame(width: 0)
                    Text(trackCount(lib)).font(V.font(10).monospacedDigit()).foregroundStyle(V.iconOff)
                    Text(lib.status).font(V.font(10)).foregroundStyle(V.iconOff).lineLimit(1)
                    Spacer()
                    InPlaylistsMenu(lib: lib, track: lib.selectedTrack)
                    ForEach(app.decks, id: \.index) { d in
                        VButton(title: "LOAD \(d.index + 1)", width: app.deckCount == 4 ? 62 : 72) { app.loadSelected(to: d.index) }
                    }
                }
                .padding(.horizontal, 10).frame(height: 26)
                .padding(.bottom, 6)
                header
                tracks(lib)
            }
            .frame(minWidth: 400)
        }
        }
        .onAppear { focus = lib.browseOnPlaylists ? .playlists : .tracks }
        .onChange(of: lib.browseOnPlaylists) { _, onPlaylists in focus = onPlaylists ? .playlists : .tracks }
        .onChange(of: focus) { _, f in
            guard let f, f != .search else { return }
            if (f == .playlists) != lib.browseOnPlaylists { lib.browseOnPlaylists = f == .playlists }
        }
        .onChange(of: lib.selectedNodeID) { _, _ in lib.search = "" }
    }

    private func trackCount(_ lib: Library) -> String {
        guard let node = lib.selectedNode else { return "" }
        let all = lib.tracks(of: node).count
        let shown = lib.visibleTracks.count
        return lib.search.isEmpty ? "\(all) tracks" : "\(shown) of \(all)"
    }

    private var header: some View {
        let lib = app.library
        return HStack(spacing: 0) {
            Text("Preview").font(V.font(10)).foregroundStyle(V.iconOff).frame(width: 120, alignment: .leading)
            Color.clear.frame(width: 34)
            col("Title", .title, nil)
            col("Artist", .artist, 170)
            col("Album", .album, 170)
            col("BPM", .bpm, 60)
            col("Key", .key, 44)
            col("Time", .time, 50)
            col("Genre", .genre, 120)
        }
        .padding(.horizontal, 16)
        .frame(height: 20)
        .background(V.labelBg)
        .clipShape(RoundedRectangle(cornerRadius: V.rounding))
        .overlay(alignment: .trailing) {
            if lib.browseOnPlaylists { EmptyView() }
        }
    }

    private func col(_ title: String, _ key: SortKey, _ width: CGFloat?) -> some View {
        let lib = app.library
        let arrow = lib.sortKey == key ? (lib.ascending ? " ▲" : " ▼") : ""
        return Text(title + arrow)
            .font(V.font(10)).foregroundStyle(V.iconOff)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width == nil ? .infinity : width, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { lib.setSort(key) }
    }

    private func tracks(_ lib: Library) -> some View {
        @Bindable var lib = lib
        let list = lib.visibleTracks
        return ScrollViewReader { proxy in
            List(selection: $lib.selectedTrackID) {
                ForEach(list) { t in
                    TrackRow(track: t, loadedOn: app.decks.firstIndex { $0.track?.url == t.url },
                             played: lib.isPlayed(t))
                        .tag(t.id)
                        .id(t.id)
                        .itemProvider {
                            DragSource.url = t.url
                            DispatchQueue.main.async { lib.selectedTrackID = t.id }   // dragging selects the row first
                            let p = NSItemProvider(object: t.url as NSURL)
                            p.suggestedName = t.title
                            return p
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(V.popupBg)
            .clipShape(RoundedRectangle(cornerRadius: V.rounding))
            .focused($focus, equals: .tracks)
            .contextMenu(forSelectionType: Track.ID.self) { ids in
                if let id = ids.first, let t = list.first(where: { $0.id == id }) {
                    ForEach(app.decks, id: \.index) { d in
                        Button("Load to Deck \(d.index + 1)") { d.load(t) }
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([t.url]) }
                    let found = lib.playlists(containing: t)
                    Menu("In Playlists (\(found.count))") {
                        ForEach(found, id: \.node.id) { f in
                            Button(f.path) { lib.reveal(t, in: f.node) }
                        }
                    }
                    .disabled(found.isEmpty)
                    Divider()
                    Button(lib.selectedNode?.children == nil ? "Remove from Playlist" : "Remove from Playlists in \(lib.selectedNode?.name ?? "")") {
                        lib.removeFromPlaylist(t)
                    }
                    Button("Remove from Library (all playlists)") { lib.removeFromLibrary(t) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let t = list.first(where: { $0.id == id }) { app.loadToFreeDeck(t) }
            }
            .onDeleteCommand { if let t = lib.selectedTrack { lib.removeFromPlaylist(t) } }
            .onChange(of: lib.browseTick) { _, _ in
                DispatchQueue.main.async { if let id = lib.selectedTrackID { proxy.scrollTo(id) } }
            }
            .overlay {
                if list.isEmpty {
                    Text(lib.roots.isEmpty
                         ? "Import your rekordbox library: in rekordbox choose File → Export Collection in xml format,\nthen click + → Import here. Playlists (.m3u8) and music folders work too."
                         : "No tracks")
                        .multilineTextAlignment(.center)
                        .font(V.font(12)).foregroundStyle(V.iconOff)
                }
            }
        }
    }
}

struct TrackRow: View {
    let track: Track
    let loadedOn: Int?
    var played = false
    var body: some View {
        HStack(spacing: 0) {
            WavePreview(track: track).frame(width: 110, height: 20).padding(.trailing, 10)
            ArtworkView(track: track, size: 26).padding(.trailing, 8)
            HStack(spacing: 5) {
                if let d = loadedOn {
                    Text("\(d + 1)").font(V.font(9)).foregroundStyle(.black)
                        .frame(width: 13, height: 13).background(RoundedRectangle(cornerRadius: 2).fill(V.deck[d]))
                }
                if played {
                    Image(systemName: "checkmark.circle.fill").font(V.font(10))
                        .foregroundStyle(V.green.opacity(0.8))
                        .help("Played this session")
                }
                Text(track.title).lineLimit(1).opacity(played ? 0.5 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(track.artist).lineLimit(1).frame(width: 170, alignment: .leading).foregroundStyle(V.iconOff)
            Text(track.album).lineLimit(1).frame(width: 170, alignment: .leading).foregroundStyle(V.iconOff)
            Text(track.bpmText).frame(width: 60, alignment: .leading).monospacedDigit()
            Text(track.key).frame(width: 44, alignment: .leading)
            Text(track.timeText).frame(width: 50, alignment: .leading).monospacedDigit()
            Text(track.genre).lineLimit(1).frame(width: 120, alignment: .leading).foregroundStyle(V.iconOff)
        }
        .font(V.font(12))
    }
}

struct DeckMixApp: App {
    @State private var app = AppModel()

    var body: some Scene {
        WindowGroup("DeckMix") {
            IsolatedHost(content: ContentView().environment(app).preferredColorScheme(.dark))
                .frame(minWidth: 1500, minHeight: 860)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1500, height: 900)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Import rekordbox XML / Playlist / Folder…") { app.library.openImportPanel() }
                    .keyboardShortcut("i")
                Button("Add Music Folder…") { app.library.openFolderPanel() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Re-read rekordbox Library") { app.library.refreshFromRekordbox() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Find rekordbox XML") { app.library.discoverRekordboxXML() }
                Divider()
                Button("Load Selected to Deck 1") { app.loadSelected(to: 0) }.keyboardShortcut(.leftArrow, modifiers: [.command])
                Button("Load Selected to Deck 2") { app.loadSelected(to: 1) }.keyboardShortcut(.rightArrow, modifiers: [.command])
            }
        }
    }
}

/// Playlist tree row; folders open and close with the browse knob or the disclosure arrow.
/// "IN PLAYLISTS" menu above the track list: every playlist holding the selected track; picking one
/// opens it with the track selected.
struct InPlaylistsMenu: View {
    let lib: Library
    let track: Track?
    var body: some View {
        let found = track.map { lib.playlists(containing: $0) } ?? []
        Menu {
            if let track, !found.isEmpty {
                ForEach(found, id: \.node.id) { f in
                    Button(f.path) { lib.reveal(track, in: f.node) }
                }
            } else {
                Text(track == nil ? "Select a track first" : "Not in any playlist")
            }
        } label: {
            Text(track == nil ? "IN PLAYLISTS" : "IN PLAYLISTS (\(found.count))")
                .font(V.font(11)).foregroundStyle(V.primary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible)
        .frame(width: 150, height: 22)
        .background(RoundedRectangle(cornerRadius: V.rounding).fill(V.textComponentBg))
        .help("Playlists that hold the selected track. Pick one to open it with the track selected.")
    }
}

struct NodeRow: View {
    let node: PlaylistNode
    @Bindable var lib: Library

    var body: some View {
        if let kids = node.children {
            DisclosureGroup(isExpanded: Binding(
                get: { lib.expanded.contains(node.id) },
                set: { open in if open { lib.expanded.insert(node.id) } else { lib.expanded.remove(node.id) } })
            ) {
                ForEach(kids) { NodeRow(node: $0, lib: lib) }
            } label: { label }
        } else {
            label
        }
    }

    private var label: some View {
        Label(node.name, systemImage: node.icon)
            .font(V.font(12))
            .tag(node.id)
            .id(node.id)
            .contextMenu {
                if node.sourcePath != nil {
                    Button("Remove from library") { lib.removeSource(node) }
                }
            }
    }
}

/// Load button drawn like the deck number badge: the deck's number on its colour.
struct LoadBadge: View {
    let deck: Int
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text("\(deck + 1)")
                .font(V.font(13))
                .foregroundStyle(.black)
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 3).fill(V.deck[deck]))
        }
        .buttonStyle(VPressStyle())
        .help("Load the selected track to deck \(deck + 1)")
    }
}

/// Waveform colour (palette icon): 3-Band, Blue or Red, like rekordbox's waveform colour setting.
/// It only changes the waveform's colours, in either waveform style (RGB or 3-Band).
struct WaveColorPicker: View {
    @Environment(AppModel.self) private var app
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: "paintpalette.fill").foregroundStyle(.white)
        }
        .help("Waveform colour: \(app.waveColor.rawValue)")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(WaveColor.allCases, id: \.self) { c in
                    Button {
                        app.waveColor = c
                        open = false
                    } label: {
                        HStack(spacing: 8) {
                            HStack(spacing: 0) {       // low / mid / high swatch
                                c.low.frame(width: 4); c.mid.frame(width: 4); c.high.frame(width: 4)
                            }
                            .frame(height: 10)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            Text(c.rawValue).font(V.font(12)).foregroundStyle(.white)
                            Spacer(minLength: 16)
                            if app.waveColor == c {
                                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)
            .frame(width: 150)
        }
    }
}

/// Xone-style filter, driven by the DDJ's BEAT FX section: LEVEL/DEPTH = FREQ, the 1 / 2 / MASTER switch
/// = where it goes, BEAT FX ON/OFF = on, BEAT ◀ ▶ = LPF / BPF / HPF. RESO is set here.
struct FilterControls: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let m = app.mixer
        HStack(spacing: 8) {
            Text("FILTER").font(V.font(10)).foregroundStyle(V.iconOff)
            VButton(title: "ON", on: m.filterOn, color: V.primary, filled: true, width: 28, height: 18, fontSize: 9, hPad: 0) {
                m.filterOn.toggle()
            }
            .help("Filter on / off (BEAT FX ON/OFF)")
            HStack(spacing: 2) {
                ForEach(MixerModel.FilterMode.allCases, id: \.self) { md in
                    VButton(title: md.name, on: m.filterMode == md, color: V.primary, width: 30, height: 18, fontSize: 9, hPad: 0) {
                        m.filterMode = md
                    }
                }
            }
            .help("Low-pass, band-pass or high-pass (BEAT ◀ ▶)")
            VKnob(value: Bindable(m).filterFreq, label: "FREQ", size: 22, defaultValue: 1, readout: hz(m.filterHz), pill: false, sideLabel: 26)
                .help("Cutoff: \(hz(m.filterHz)) (BEAT FX LEVEL/DEPTH)")
            VKnob(value: Bindable(m).filterReso, label: "RESO", size: 22, defaultValue: 0.3,
                  readout: "\(Int(m.filterReso * 100))%", pill: false, sideLabel: 26)
                .help("Resonance: \(Int(m.filterReso * 100))%")
            HStack(spacing: 2) {
                ForEach(MixerModel.FilterTarget.allCases, id: \.self) { t in
                    VButton(title: t.name, on: m.filterTarget == t, color: V.primary, width: t == .master ? 46 : 20, height: 18, fontSize: 9, hPad: 0) {
                        m.filterTarget = t
                    }
                }
            }
            .help("Filter and reverb on channel 1, channel 2 or the master (BEAT FX 1 / 2 / MASTER)")
        }
    }

    private func hz(_ f: Double) -> String { f >= 1000 ? String(format: "%.1f kHz", f / 1000) : "\(Int(f)) Hz" }
}

/// REVERB in the top bar: shows the send level and opens the reverb's controls.
struct ReverbButton: View {
    @Environment(AppModel.self) private var app
    @State private var open = false

    var body: some View {
        let m = app.mixer
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                Text("REVERB").font(V.font(10)).foregroundStyle(m.reverbSend > 0.01 ? V.primary : V.iconOff)
                // send level as a short bar
                ZStack(alignment: .leading) {
                    Capsule().fill(V.labelBg)
                    Capsule().fill(V.primary).frame(width: 30 * m.reverbSend)
                }
                .frame(width: 30, height: 2)
            }
            .contentShape(Rectangle())
        }
        .help("Reverb: send \(Int(m.reverbSend * 100))% from \(m.filterTarget == .master ? "the master" : "channel " + m.filterTarget.name) (CUE/MASTER knob, 1 / 2 / MASTER switch) — click for its controls")
        .popover(isPresented: $open, arrowEdge: .bottom) { ReverbPanel().environment(app) }
    }
}

/// The reverb's controls, laid out like a two-row pedal: DECAY · type · modulation · MIX on top,
/// PRE-DELAY · LOW · HIGH · SHIMMER below, and the SEND the DDJ's HEADPHONES MIX (CUE/MASTER) knob sets.
struct ReverbPanel: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let m = app.mixer
        VStack(spacing: 14) {
            HStack(alignment: .top, spacing: 18) {
                VKnob(value: Bindable(m).reverbDecay, label: "DECAY", size: 36, defaultValue: 0.5,
                      readout: "\(Int(m.reverbDecay * 100))%", pill: false)
                selector("VERB", MixerModel.VerbType.allCases.map { t in (t.name, m.reverbType == t, { m.reverbType = t }) })
                selector("MOD", MixerModel.VerbMod.allCases.map { md in (md.name, m.reverbMod == md, { m.reverbMod = md }) })
                VKnob(value: Bindable(m).reverbMix, label: "MIX", size: 36, defaultValue: 0.5,
                      readout: "\(Int(m.reverbMix * 100))%", pill: false)
            }
            HStack(alignment: .top, spacing: 18) {
                VKnob(value: Bindable(m).reverbPredelay, label: "PRE-DELAY", size: 36, defaultValue: 0.15,
                      readout: "\(Int(m.reverbPredelay * 500)) ms", pill: false)
                VKnob(value: Bindable(m).reverbLow, label: "LOW", size: 36, bipolar: true, defaultValue: 0.5,
                      readout: String(format: "%+.0f dB", (m.reverbLow - 0.5) * 18), pill: false)
                VKnob(value: Bindable(m).reverbHigh, label: "HIGH", size: 36, bipolar: true, defaultValue: 0.5,
                      readout: String(format: "%+.0f dB", (m.reverbHigh - 0.5) * 18), pill: false)
                VKnob(value: Bindable(m).reverbShimmer, label: "SHIMMER", size: 36, defaultValue: 0,
                      readout: "\(Int(m.reverbShimmer * 100))%", pill: false)
            }
            Rectangle().fill(V.labelBg).frame(height: 1)
            HStack(spacing: 10) {
                VKnob(value: Bindable(m).reverbSend, label: "SEND", size: 26, defaultValue: 0,
                      readout: "\(Int(m.reverbSend * 100))%", pill: false, sideLabel: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Send: CUE/MASTER knob")
                    Text("From: \(m.filterTarget == .master ? "MASTER" : "CH " + m.filterTarget.name) (1 / 2 / MASTER switch)")
                }
                .font(V.font(10)).foregroundStyle(V.iconOff)
                .fixedSize()
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(width: 330)
    }

    private func selector(_ title: String, _ items: [(String, Bool, () -> Void)]) -> some View {
        VStack(spacing: 4) {
            Text(title).font(V.font(10)).foregroundStyle(V.bodyText)
            ForEach(items.indices, id: \.self) { i in
                VButton(title: items[i].0, on: items[i].1, color: V.primary, width: 54, height: 18, fontSize: 9, hPad: 0, action: items[i].2)
            }
        }
    }
}
