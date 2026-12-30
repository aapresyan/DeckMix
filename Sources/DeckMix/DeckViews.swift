import SwiftUI

// MARK: - Deck (Vital style)

struct DeckPanel: View {
    @Environment(AppModel.self) private var app
    @Bindable var deck: DeckModel
    var mirrored = false
    /// Low panel, two of them above each other (two controllers): the info and time rows without captions.
    var compact = false

    var body: some View {
        let accent = V.deck[deck.index]
        VSection(title: "DECK \(deck.index + 1)", accent: accent, power: deck.playing) {
            HStack(spacing: 8) {
                if mirrored { tempo }
                VStack(spacing: compact ? 4 : 10) {
                    infoRow
                    timeRow
                    // CUE/PLAY, the CDJ loop block, the pads in two rows like the DDJ-400, then small SYNC / MASTER / QUANTIZE
                    // Every column starts at the loop names' baseline row and ends level with BEAT JUMP.
                    HStack(alignment: .top, spacing: 16) {
                        cuePlay.padding(.top, z.cap + 3)
                        loopBlock
                        padSection
                        syncColumn.padding(.top, z.cap + 3)
                    }
                    .frame(height: z.bottom)
                    .padding(.bottom, compact ? 2 : 6)          // breathing room under the buttons
                }
                .overlay(alignment: .bottomTrailing) {
                    if let m = deck.message {
                        Text(m).font(V.font(10)).foregroundStyle(V.amber).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: V.rounding).fill(V.background.opacity(0.9)))
                            .onTapGesture { deck.message = nil }
                    }
                }
                if !mirrored { tempo }
            }
        }
        .trackDrop(deck: deck.index)
    }

    // MARK: rows

    /// 4 decks: which deck this side of the controller plays (1 / 3 on the left, 2 / 4 on the right).
    private var sideSwitch: some View {
        let s = deck.index % 2
        return VStack(spacing: 4) {
            ForEach([s, s + 2], id: \.self) { i in
                VButton(title: "\(i + 1)", on: app.side[s] == i, filled: true, width: 24, height: 24, fontSize: 11, hPad: 0) {
                    if app.side[s] != i { app.switchSide(s) }
                }
                .help("Play deck \(i + 1) on this side of the controller")
            }
        }
    }

    private var art: CGFloat { compact ? 24 : 52 }
    private var titleText: String {
        guard let t = deck.track else { return "No track" }
        return compact && !t.artist.isEmpty ? "\(t.artist) – \(t.title)" : t.title
    }

    private var infoRow: some View {
        HStack(spacing: 6) {
            if compact {
                Text("\(deck.index + 1)").font(V.font(14)).foregroundStyle(.black)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: V.rounding).fill(V.deck[deck.index]))
            } else if app.deckCount == 4 { sideSwitch }
            VWell(rounding: V.rounding) {
                Group {
                    if let t = deck.track { ArtworkView(track: t, size: art) }
                    else { Color.clear.frame(width: art, height: art) }
                }
            }
            VReadout(label: deck.track?.artist.isEmpty == false ? deck.track!.artist.uppercased() : "TRACK", caption: !compact) {
                Text(deck.loading ? "Loading…" : titleText)
                    .font(V.font(compact ? 14 : 16, light: true))
                    .padding(.horizontal, 8)
            }
            VReadout(label: "BPM", valueColor: deck.syncOn ? V.primary : .white, caption: !compact) {
                Text(deck.currentBPM.map { String(format: "%.2f", $0) } ?? "--.--").font(V.font(18, light: true)).monospacedDigit()
            }
            .frame(width: 74)
            VReadout(label: "KEY", caption: !compact) {
                Text(deck.track?.key.isEmpty == false ? deck.track!.key : "--").font(V.font(18, light: true))
            }
            .frame(width: 46)
        }
        .frame(height: compact ? 24 : 56)
    }

    private var timeRow: some View {
        HStack(spacing: 6) {
            VReadout(label: "REMAIN", caption: !compact) {
                LiveCanvas(interval: 0.1) { gc, size in
                    let pos = deck.hasTrack ? deck.position : 0
                    gc.readout("-" + clock(deck.duration - pos), size: 18, light: true, color: .white,
                               in: CGRect(origin: .zero, size: size), minScale: 0.6)
                }
            }
            .frame(width: 84)
            VWell(rounding: V.rounding) {
                VStack(spacing: 0) {
                    hotCueMarkers.frame(height: 8)
                    OverviewWaveform(deck: deck)
                }
                .padding(.horizontal, 4).padding(.vertical, compact ? 1 : 3)
            }
            VReadout(label: "BEAT", caption: !compact) {
                LiveCanvas(interval: 0.1) { gc, size in
                    gc.readout(barBeat(deck.hasTrack ? deck.position : 0), size: 18, light: true, color: .white,
                               in: CGRect(origin: .zero, size: size), minScale: 0.6)
                }
            }
            .frame(width: 56)
        }
        .frame(height: compact ? 28 : 52)
    }

    private var hotCueMarkers: some View {
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                ForEach(0..<8, id: \.self) { i in
                    if let h = deck.hotCues[i], deck.duration > 0 {
                        Text(String(UnicodeScalar(65 + i)!))
                            .font(V.font(7)).foregroundStyle(.black)
                            .frame(width: 8, height: 8)
                            .background(RoundedRectangle(cornerRadius: 1.5).fill(V.hotCue[i]))
                            .offset(x: CGFloat(h / deck.duration) * g.size.width - 4)
                    }
                }
            }
        }
    }

    // MARK: physical controls (CDJ-style layout, Pioneer-like colours from Radix)

    private enum P {
        static let cue = V.hex(0xE2661A)   // CUE ring: the step-9 orange a little toned down (a quarter of the way to step 8)
        static let play = V.hex(0x449B54)  // PLAY ring: the step-9 green a little toned down (a quarter of the way to step 8)
        static let loop = V.amber.dulled   // loop buttons (and BEAT LOOP pads)
        static let master = V.orange.dulled
        static let quantize = V.red.dulled
        static let print = V.iconOff
    }

    private var padSection: some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Rectangle().fill(V.labelBg).frame(height: 1)
                ForEach(Array(DeckModel.PadMode.allCases.enumerated()), id: \.element) { i, m in
                    if i > 0 { Rectangle().fill(V.labelBg).frame(width: 1, height: 12) }
                    Button {
                        // BEAT JUMP again moves to its next page (1-8 / 16-128 / 1/32-1/4 beats), like the DDJ's button
                        if m == .beatJump && deck.padMode == .beatJump { deck.flipJumpPage() } else { deck.padMode = m }
                    } label: {
                        HStack(spacing: 3) {
                            // 4 decks leave less room: BEAT LOOP / BEAT JUMP shortened to LOOP / JUMP
                            Text(app.deckCount == 4 && m != .hotCue && m != .sampler ? String(m.rawValue.dropFirst(5)) : m.rawValue).font(V.font(9))
                                .foregroundStyle(deck.padMode == m ? V.primary : P.print)
                                .fixedSize()
                            if m == .beatJump {
                                // page dots: 1-8 beats, 16-128 beats, 1/32-1/4 beat
                                HStack(spacing: 2) {
                                    ForEach(0..<3, id: \.self) { pg in
                                        Circle().fill(deck.jumpPage == pg ? (deck.padMode == .beatJump ? V.primary : P.print) : P.print.opacity(0.35))
                                            .frame(width: 3, height: 3)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(m == .beatJump ? "Beat jump — click again for the other page (1–8 / 16–128 beats)" : m.rawValue.capitalized)
                    if m == .sampler && deck.playsNotes && deck.padMode == .sampler {
                        // note pads: octave down / up
                        HStack(spacing: 3) {
                            Button { deck.shiftOctave(-1) } label: { Text("−").font(V.font(10)).foregroundStyle(P.print) }
                                .buttonStyle(.plain).help("Octave down")
                            Text("\(deck.noteOctave >= 0 ? "+" : "")\(deck.noteOctave)").font(V.font(9)).monospacedDigit()
                                .foregroundStyle(V.primary).frame(width: 14)
                            Button { deck.shiftOctave(1) } label: { Text("+").font(V.font(10)).foregroundStyle(P.print) }
                                .buttonStyle(.plain).help("Octave up")
                        }
                    }
                }
                Rectangle().fill(V.labelBg).frame(height: 1)
            }
            .frame(height: z.cap, alignment: .top)
            HStack(spacing: 8) {
                VStack(spacing: compact ? 5 : 8) {
                    HStack(spacing: 5) { ForEach(0..<4, id: \.self) { pad($0) } }
                    HStack(spacing: 5) { ForEach(4..<8, id: \.self) { pad($0) } }
                }
                if deck.padMode == .sampler { samplerLevel }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    /// SAMPLER volume, set here only: the notes on the left decks, the drums on the right ones.
    private var samplerLevel: some View {
        let v = deck.playsNotes ? app.noteLevel : app.drumLevel
        return VKnob(value: deck.playsNotes ? Bindable(app).noteLevel : Bindable(app).drumLevel,
                     label: "LEVEL", size: compact ? 30 : 34, defaultValue: 0.5,
                     readout: v < 0.005 ? "OFF" : String(format: "%+.1f", 20 * log10(2 * v)), pill: false)
            .frame(width: 38)
            .help("Volume of the \(deck.playsNotes ? "notes" : "drums") — double-click for the normal level")
    }

    @ViewBuilder private func pad(_ i: Int) -> some View {
        let lit = deck.litPad == i
        let look = padLook(i)
        PressButton(down: { deck.padDown(i, shifted: NSEvent.modifierFlags.contains(.shift)) }, up: { deck.padUp(i) }) {
            ZStack(alignment: .topLeading) {
                Color.clear
                padLabel(i, look.label).font(V.font(11)).monospacedDigit()
                    .foregroundStyle(look.on ? (deck.padMode == .beatJump ? Color.white.opacity(0.85) : look.color) : P.print)
                    .lineLimit(1).fixedSize()
                    .padding(.leading, 6).padding(.top, 5)
                VStack {
                    Spacer()
                    Capsule().fill(look.on ? look.color : look.color.opacity(0.18))
                        .frame(height: 3)
                        .glow(look.color, look.on, radius: 1.5, opacity: 0.25)
                        .padding(.horizontal, 6).padding(.bottom, 5)
                }
            }
            .physical(RoundedRectangle(cornerRadius: V.rounding), base: lit ? V.labelBg : V.buttonFace)
        }
        .help(look.help)
    }

    /// Beat-jump pads: arrow and number as two pieces with one fixed gap, so every pad is spaced the same.
    @ViewBuilder private func padLabel(_ i: Int, _ text: String) -> some View {
        if deck.padMode == .beatJump {
            let b = deck.jumpSizes[i]
            let n = Text(DeckModel.beatsText(abs(b)))
            HStack(spacing: 6) {
                if b < 0 { Text("◀"); n } else { n; Text("▶") }
            }
        } else {
            Text(text)
        }
    }

    private func padLook(_ i: Int) -> (label: String, color: Color, on: Bool, help: String) {
        switch deck.padMode {
        case .hotCue:
            let set = deck.hotCues[i] != nil
            let name = String(UnicodeScalar(65 + i)!)
            return (name, V.hotCue[i].dulled, set, set ? "Hot cue \(name) — shift-click to delete" : "Set hot cue \(name)")
        case .beatJump:
            let b = deck.jumpSizes[i]
            let n = DeckModel.beatsText(abs(b))
            let back = b < 0
            return (back ? "◀\u{2002}\(n)" : "\(n)\u{2002}▶", V.primary.dulled, deck.litPad == i, "Jump \(back ? "back" : "forward") \(n) beat\(abs(b) == 1 ? "" : "s")")
        case .sampler where deck.playsNotes:
            let name = NoteSynth.name(i, octave: deck.noteOctave)
            return (name, V.primary.dulled, deck.litPad == i, "Play \(name) (A minor) — octave with − / + next to SAMPLER, or SHIFT + pad 1 / 2 on the DDJ")
        case .sampler:
            let name = Sampler.names[i]
            return (name, V.hotCue[i].dulled, deck.litPad == i, "Play \(name.lowercased()) (909 kit) — shift-click to stop it")
        case .beatLoop:
            let b = DeckModel.loopBeats[i]
            return (DeckModel.beatsText(b), P.loop, isLoop(b), "\(DeckModel.beatsText(b))-beat loop")
        }
    }

    /// Loop section laid out like the CDJ-3000X: three rows joined by printed lines that run out to
    /// their section name — IN/CUE · OUT · RELOOP/EXIT → LOOP, 4 · 8 → BEAT LOOP, ◀ BEAT JUMP ▶.
    private var loopBlock: some View {
        VStack(alignment: .leading, spacing: z.gap) {
            HStack(spacing: 0) {
                loopCell("IN/CUE", above: true) {
                    loopButton("IN", size: z.ring, ringed: true, lit: deck.loopIn != nil && !deck.loopActive) { deck.setLoopIn() }
                }
                link(above: true, size: z.ring)
                loopCell("OUT", above: true) {
                    loopButton("OUT", size: z.ring, ringed: true, lit: deck.loopActive) { deck.setLoopOut() }
                }
                link(above: true, size: z.ring)
                loopCell("RELOOP/EXIT", above: true) {
                    loopButton("", size: z.dot, ringed: false, dot: true, lit: deck.loopActive) { deck.reloopExit() }
                }
                section("LOOP", above: true, size: z.ring)
            }
            HStack(spacing: 0) {
                loopCell("4", above: false) {
                    loopButton("◀", size: z.beat, ringed: false, lit: isLoop(4)) { deck.loopActive ? deck.resizeLoop(0.5) : deck.beatLoop(4) }
                }
                link(above: false, size: z.beat)
                loopCell("8", above: false) {
                    loopButton("▶", size: z.beat, ringed: false, lit: isLoop(8)) { deck.loopActive ? deck.resizeLoop(2) : deck.beatLoop(8) }
                }
                section("BEAT LOOP", above: false, size: z.beat)
            }
            HStack(spacing: 6) {
                square("◀") { deck.beatJump(-4) }
                VStack(spacing: 0) { Text("BEAT"); Text("JUMP") }
                    .font(V.font(8)).foregroundStyle(V.bodyText).fixedSize()
                square("▶") { deck.beatJump(4) }
            }
            .help("Beat jump 4 beats back / forward")
        }
        .fixedSize()
    }

    /// Sizes of the button area; `low` = the two panels above each other with two controllers.
    private struct Sizes {
        let cap: CGFloat, tag: CGFloat, ring: CGFloat, dot: CGFloat, beat: CGFloat, jump: CGFloat, gap: CGFloat, big: CGFloat
        /// The three loop rows: names + IN/OUT, 4/8 + tags, BEAT JUMP.
        var bottom: CGFloat { (cap + 3 + ring) + (beat + 3 + tag) + jump + 2 * gap }
        static let normal = Sizes(cap: 20, tag: 12, ring: 32, dot: 30, beat: 26, jump: 24, gap: 10, big: 54)   // cap includes the gap under the names
        static let low = Sizes(cap: 15, tag: 10, ring: 26, dot: 24, beat: 20, jump: 20, gap: 5, big: 41)
    }
    private var z: Sizes { compact ? .low : .normal }
    /// The whole deck panel's height: info row 56, time row 52, the button area, their 10 pt gaps,
    /// 6 pt under the buttons and the section's padding. The deck row uses it as a fixed height.
    static let height: CGFloat = 56 + 10 + 52 + 10 + Sizes.normal.bottom + 6 + 2 * (V.padding + 2)
    static let compactHeight: CGFloat = 24 + 4 + 28 + 4 + Sizes.low.bottom + 2 + 2 * (V.padding + 2)
    private static let cellW: CGFloat = 36       // every loop column the same width, so 4 sits under IN and 8 under OUT
    private static let printLine = Color.white.opacity(0.22)

    /// A loop button with its printed name above it (top row) or its small grey tag below it (4 / 8).
    private func loopCell<B: View>(_ name: String, above: Bool, @ViewBuilder button: () -> B) -> some View {
        VStack(spacing: 3) {
            if above {
                Text(name).font(V.font(8)).foregroundStyle(V.bodyText).fixedSize().frame(height: z.cap, alignment: .top)
                    .offset(y: 2)      // 2 pt closer to the button
            }
            button()
            if !above {
                Text(name).font(V.font(7)).foregroundStyle(V.bodyText).fixedSize()
                    .padding(.horizontal, 5).frame(height: z.tag)
                    .background(RoundedRectangle(cornerRadius: 2).fill(V.labelBg))
            }
        }
        .frame(width: Self.cellW)
    }

    /// Printed line between two buttons, level with their centres.
    private func link(above: Bool, size: CGFloat, width: CGFloat = 10) -> some View {
        VStack(spacing: 3) {
            if above { Color.clear.frame(height: z.cap) }
            Rectangle().fill(Self.printLine).frame(width: width, height: 1).frame(height: size)
            if !above { Color.clear.frame(height: z.tag) }
        }
        .frame(width: width)      // the spacers above/below must not stretch the gap
    }

    /// Line running out to the section's name, like the printing on the CDJ.
    private func section(_ name: String, above: Bool, size: CGFloat) -> some View {
        VStack(spacing: 3) {
            if above { Color.clear.frame(width: 0, height: z.cap) }
            HStack(spacing: 6) {
                Rectangle().fill(Self.printLine).frame(width: 16, height: 1)
                Text(name).font(V.font(8)).foregroundStyle(V.bodyText).fixedSize()
            }
            .frame(height: size)
            .padding(.leading, 0)
            if !above { Color.clear.frame(width: 0, height: z.tag) }
        }
        .padding(.leading, 6)
    }

    /// Round loop button: IN / OUT have an amber ring, RELOOP an amber dot, 4 / 8 an amber number.
    private func loopButton(_ title: String, size: CGFloat, ringed: Bool, dot: Bool = false, lit: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                // same thin lit border as MASTER / QUANTIZE, on every loop button
                Circle().inset(by: 1).stroke(P.loop.opacity(lit ? 1 : 0), lineWidth: 2)
                if dot { Circle().fill(P.loop.opacity(lit ? 1 : 0.55)).frame(width: size * 0.32) }
                if !title.isEmpty {
                    Text(title).font(V.font(ringed ? 7.5 : 10))
                        .foregroundStyle(ringed ? (lit ? P.loop : P.print) : P.loop.opacity(lit ? 1 : 0.7)).fixedSize()
                }
            }
            .frame(width: size, height: size)
            .physical(Circle(), base: V.buttonFace, depth: 2.5)
            .glow(P.loop, lit)
        }
        .buttonStyle(PhysicalButtonStyle())
    }

    /// SYNC, MASTER and QUANTIZE stacked, as tall as CUE + PLAY.
    private var syncColumn: some View {
        VStack(spacing: 0) {
            rect("SYNC", color: .white, lit: deck.syncOn) { deck.syncPressed() }
            Spacer(minLength: 4)
            rect("MASTER", color: P.master, lit: deck.isMaster) { deck.makeMaster?(deck.index) }
                .help("Tempo master — synced decks follow it (or hold BEAT SYNC on the DDJ)")
            Spacer(minLength: 4)
            rect("QUANTIZE", color: P.quantize, lit: deck.quantize) { deck.quantize.toggle() }
        }
    }

    /// CUE above PLAY/PAUSE, like a CDJ.
    private var cuePlay: some View {
        VStack(spacing: z.bottom - z.cap - 3 - 2 * z.big) {
            // CUE: lit whenever a track is loaded (whatever PLAY is doing); off and inactive on an empty deck.
            PressButton(down: { deck.cueDown() }, up: { deck.cueUp() }) {
                big(Text("CUE").font(V.font(11)), color: P.cue, lit: deck.hasTrack)
            }
            .allowsHitTesting(deck.hasTrack)
            .opacity(deck.hasTrack ? 1 : 0.45)
            // PLAY/PAUSE: lit while playing, off when paused, inactive on an empty deck.
            Button { deck.playPause() } label: {
                big(Image(systemName: "playpause.fill").font(.system(size: 12, weight: .semibold)), color: P.play, lit: deck.playing)
            }
            .buttonStyle(PhysicalButtonStyle())
            .disabled(!deck.hasTrack)
            .opacity(deck.hasTrack ? 1 : 0.45)
        }
    }

    private func print2(_ a: String, _ b: String) -> some View {
        VStack(alignment: .leading, spacing: 0) { Text(a); Text(b) }
            .font(V.font(8)).foregroundStyle(P.print).fixedSize()
    }

    private func ring(_ title: String, size: CGFloat, color: Color, lit: Bool, dot: Bool = false,
                      caption: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            Button(action: action) {
                ZStack {
                    Circle().inset(by: 1.5).stroke(color.opacity(lit ? 1 : 0.4), lineWidth: 2.5)
                    if dot { Circle().fill(color.opacity(lit ? 1 : 0.45)).frame(width: size * 0.35) }
                    Text(title).font(V.font(9)).foregroundStyle(lit ? color : P.print).fixedSize()
                }
                .frame(width: size, height: size)
                .physical(Circle(), base: V.buttonFace, depth: 2.5)
                .glow(color, lit)
            }
            .buttonStyle(PhysicalButtonStyle())
            Text(caption).font(V.font(7)).foregroundStyle(P.print).fixedSize()
        }
    }

    private func square(_ s: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(s).font(V.font(10)).foregroundStyle(V.bodyText)
                .frame(width: 38, height: z.jump)
                .physical(RoundedRectangle(cornerRadius: V.rounding), base: V.buttonFace, depth: 2.5)
        }
        .buttonStyle(PhysicalButtonStyle())
    }

    private func rect(_ s: String, color: Color, lit: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(s).font(V.font(8)).multilineTextAlignment(.center)
                .foregroundStyle(lit ? color : P.print)
                .lineLimit(1).fixedSize()
                .frame(width: 52, height: 22)
                .overlay(RoundedRectangle(cornerRadius: V.rounding).inset(by: 1).stroke(color.opacity(lit ? 1 : 0), lineWidth: 2))
                .physical(RoundedRectangle(cornerRadius: V.rounding), base: V.buttonFace, depth: 2.5)
                .glow(color, lit)
        }
        .buttonStyle(PhysicalButtonStyle())
    }

    private func big<L: View>(_ label: L, color: Color, lit: Bool) -> some View {
        label
            .foregroundStyle(lit ? color : P.print)
            .frame(width: z.big, height: z.big)
            .overlay(Circle().inset(by: 1).stroke(color.opacity(lit ? 1 : 0), lineWidth: 2))   // same thin lit border as MASTER / QUANTIZE
            .physical(Circle(), base: V.buttonFace, depth: 3.5)
            .glow(color, lit, radius: 2.5)
    }

    private var tempo: some View {
        VStack(spacing: 4) {
            Text(String(format: "%+.1f%%", deck.pitch * 100)).font(V.font(10)).monospacedDigit()
                .foregroundStyle(deck.syncOn && !deck.isMaster ? V.primary : V.bodyText)
            VWell(rounding: V.rounding) {
                VSlider(value: Binding(get: { (1 - deck.pitchFader) / 2 }, set: { deck.setPitchFader(1 - $0 * 2) }),
                        fill: V.primary, fromCentre: true, defaultValue: 0.5)
                    .padding(.vertical, 4)
            }
            .frame(width: 42)
            Button { deck.cycleRange() } label: {
                Text(deck.range >= 1 ? "WIDE" : "±\(Int(deck.range * 100))").font(V.font(10))
                    .foregroundStyle(V.bodyText)
                    .frame(width: 42, height: 18)
                    .background(RoundedRectangle(cornerRadius: V.rounding).fill(V.labelBg))
            }
            .buttonStyle(.plain)
            .help("Tempo range (SHIFT + BEAT SYNC on the DDJ)")
        }
        .frame(width: 46)
        .opacity(deck.syncOn && !deck.isMaster ? 0.6 : 1)
    }

    // MARK: helpers

    private func clock(_ s: Double) -> String {
        let t = max(0, s)
        return String(format: "%02d:%02d.%d", Int(t) / 60, Int(t) % 60, Int((t - floor(t)) * 10))
    }

    private func barBeat(_ pos: Double) -> String {
        guard let bl = deck.beatLength, deck.hasTrack else { return "--.-" }
        let idx = floor((pos - deck.firstBeat) / bl + 0.0001)
        let bar = Int(floor(idx / 4)) + 1
        let beat = Int(idx - floor(idx / 4) * 4) + 1
        return "\(bar).\(beat)"
    }

    private func isLoop(_ beats: Double) -> Bool {
        deck.loopActive && abs(((deck.loopOut ?? 0) - (deck.loopIn ?? 0)) - beats * (deck.beatLength ?? 0.5)) < 0.002
    }

    private func loopText(_ len: Double) -> String {
        guard let bl = deck.beatLength else { return String(format: "%.2fs", len) }
        let beats = len / bl
        if abs(beats - 0.25) < 0.01 { return "1/4 BEAT" }
        if abs(beats - 0.5) < 0.01 { return "1/2 BEAT" }
        if abs(beats - beats.rounded()) < 0.01 { return "\(Int(beats.rounded())) BEAT\(beats > 1 ? "S" : "")" }
        return String(format: "%.2f BEATS", beats)
    }
}

// MARK: - Mixer (Vital style, Xone:96 EQ)

struct MixerPanel: View {
    let app: AppModel

    var body: some View {
        VSection(title: "MIXER", power: nil) {
            HStack(alignment: .top, spacing: 4) {
                // two controllers: 1 2 | 3 4, each controller's channels on its side
                // one with 4 decks: 3 1 | 2 4, like a four-channel mixer
                let left = app.splitLayout ? [0, 1] : app.deckCount == 4 ? [2, 0] : [0]
                let right = app.splitLayout ? [2, 3] : app.deckCount == 4 ? [1, 3] : [1]
                ForEach(left, id: \.self) { ChannelStrip(deck: app.allDecks[$0], tall: app.splitLayout) }
                masterColumn(app.mixer)
                ForEach(right, id: \.self) { ChannelStrip(deck: app.allDecks[$0], tall: app.splitLayout) }
            }
        }
        .frame(width: app.deckCount == 4 ? 248 : 152)
    }

    private func meters(_ decks: [Int]) -> some View {
        HStack(spacing: 2) {
            ForEach(decks, id: \.self) { i in
                let d = app.allDecks[i]
                XoneMeter(level: { let p = d.p.pointee; return max(p.meterL, p.meterR) }, segments: 16)
            }
        }
    }

    private func pair(_ name: String, _ l: Binding<Double>, _ r: Binding<Double>, _ normal: Double,
                      _ text: (Double) -> String) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                VKnob(value: l, label: name, size: 20, defaultValue: normal, showName: false)
                    .help("\(name) on the \(app.controllerNames[0] ?? "left controller"): \(text(l.wrappedValue))")
                VKnob(value: r, label: name, size: 20, defaultValue: normal, showName: false)
                    .help("\(name) on the \(app.controllerNames[1] ?? "right controller"): \(text(r.wrappedValue))")
            }
            Text(name).font(V.font(9)).foregroundStyle(V.bodyText).fixedSize()
        }
    }

    private func masterColumn(_ m: MixerModel) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 3) {
                // channel 1 and channel 2 levels, the dB marks centred between them
                // the decks each side of the controller plays (two controllers: all four)
                meters(app.splitLayout ? [0, 1] : [app.side[0]])
                MeterScale(segments: 16).frame(width: 20)
                meters(app.splitLayout ? [2, 3] : [app.side[1]])
            }
            .frame(maxHeight: .infinity)
            if app.splitLayout {
                // left knob: the left controller's headphones, right knob: the right one's
                pair("CUE MIX", Bindable(m).cueMix, Bindable(m).cueMix2, 0) { $0 < 0.05 ? "CUE" : $0 > 0.95 ? "MASTER" : "\(Int($0 * 100))%" }
                pair("PHONES", Bindable(m).headphones, Bindable(m).headphones2, 0.7) { "\(Int($0 * 100))%" }
            } else {
                VKnob(value: Bindable(m).cueMix, label: "CUE MIX", size: 22, defaultValue: 0,
                      readout: m.cueMix < 0.05 ? "CUE" : m.cueMix > 0.95 ? "MASTER" : "\(Int(m.cueMix * 100))%", pill: false, cut: true)
                VKnob(value: Bindable(m).headphones, label: "PHONES", size: 22, defaultValue: 0.7,
                      readout: "\(Int(m.headphones * 100))%", pill: false, cut: true)
            }
        }
        .frame(width: 44)
    }
}

/// GAIN + Xone:96 4-band EQ + CUE + meter + fader.
struct ChannelStrip: View {
    @Bindable var deck: DeckModel
    /// Tall mixer (two controllers): larger, spread-out knobs and a short fader instead of a very long one.
    var tall = false

    var body: some View {
        VStack(spacing: tall ? 8 : 4) {
            // knobs first, from the top
            VStack(spacing: 2) {
                VKnob(value: $deck.trim, label: "GAIN", size: tall ? 30 : 26, bipolar: true,
                      readout: String(format: "%+.1f", 20 * log10(max(EQCurve.trimGain(deck.trim), 1e-6))), pill: false, cut: true)
                if tall { Spacer(minLength: 0) }
                VKnob(value: $deck.eqHigh, label: "HI", size: tall ? 30 : 26, bipolar: true, killValue: 0,
                      readout: EQCurve.dbText(kill: deck.eqHigh), pill: false, cut: true)
                if tall { Spacer(minLength: 0) }
                VKnob(value: $deck.eqHiMid, label: "HI MID", size: tall ? 30 : 26, bipolar: true, killValue: 0,
                      readout: String(format: "%+.1f", EQCurve.midDb(deck.eqHiMid)), pill: false, cut: true)
                if tall { Spacer(minLength: 0) }
                VKnob(value: $deck.eqLoMid, label: "LO MID", size: tall ? 30 : 26, bipolar: true, killValue: 0,
                      readout: String(format: "%+.1f", EQCurve.midDb(deck.eqLoMid)), pill: false, cut: true)
                if tall { Spacer(minLength: 0) }
                VKnob(value: $deck.eqLow, label: "LO", size: tall ? 30 : 26, bipolar: true, killValue: 0,
                      readout: EQCurve.dbText(kill: deck.eqLow), pill: false, cut: true)
            }
            VButton(title: "CUE", on: deck.pfl, color: V.primary, filled: true, width: 28, height: 18, fontSize: 9, hPad: 0) { deck.pfl.toggle() }
            // meter + volume fader below the knobs
            // volume fader (its level meter is in the middle column)
            VWell(rounding: V.rounding) {
                VSlider(value: $deck.fader, fill: V.primary).padding(.vertical, 4)
            }
            .frame(width: 28)
            .frame(minHeight: 50, maxHeight: tall ? 105 : .infinity)
        }
        .frame(width: 44)
        .trackDrop(deck: deck.index)
    }
}

// MARK: - Xone-style meters

/// dB marks beside a meter ladder (top LED = +10), spaced like the Xone's printed scale.
struct MeterScale: View {
    var segments = 12
    var body: some View {
        let labels = segments >= 16
            ? ["+10", "+6", "+3", "0", "-3", "-6", "-9", "-12", "-18", "-24"]
            : ["+10", "+6", "0", "-6", "-12", "-24"]
        VStack(spacing: 0) {
            ForEach(Array(labels.enumerated()), id: \.offset) { i, t in
                Text(t).font(V.font(7)).monospacedDigit().foregroundStyle(t == "0" ? V.bodyText : V.iconOff)
                    .frame(maxWidth: .infinity, alignment: .center)
                if i < labels.count - 1 { Spacer(minLength: 0) }
            }
        }
        .frame(minHeight: 60, idealHeight: 60, maxHeight: .infinity)
    }
}

/// Segmented LED ladder like the Xone meters: green, amber from +3, red at the top.
/// 0 dBFS peak reads +6 on the scale; each LED is one printed step.
struct XoneMeter: View {
    let level: () -> Float
    var segments = 12
    static let steps16: [Double] = [-24, -21, -18, -15, -12, -9, -6, -4, -3, -2, -1, 0, 3, 6, 8, 10]
    var body: some View {
        let steps: [Double] = segments >= 16 ? Self.steps16 : [-24, -18, -12, -9, -6, -3, 0, 2, 4, 6, 8, 10]
        LiveCanvas(interval: 1.0 / 30) { gc, size in
            // a column of LEDs, top = loudest step, 2 pt apart (as the old VStack laid them out)
            let db = 20 * log10(max(Double(level()), 1e-5)) + 6
            let n = steps.count, gap: CGFloat = 2
            let segH = max(0, (size.height - gap * CGFloat(n - 1)) / CGFloat(n))
            for row in 0..<n {
                let st = steps[n - 1 - row]
                let c = st >= 8 ? V.red : st >= 3 ? V.amber : V.green
                let on = db >= st
                let p = Path(roundedRect: CGRect(x: 0, y: CGFloat(row) * (segH + gap), width: size.width, height: segH), cornerRadius: 1)
                if on && V.glow { gc.fill(p, with: .color(c), glow: c.opacity(0.2), radius: 1) }
                else { gc.fill(p, with: .color(on ? c : c.opacity(0.12))) }
            }
        }
        .frame(width: 2)
        .frame(minHeight: 60, idealHeight: 60, maxHeight: .infinity)
    }
}

/// Master level in the top bar: L over R as two horizontal LED rows, same steps and colours as the mixer.
struct HMasterMeter: View {
    let left: () -> Float
    let right: () -> Float
    var body: some View {
        LiveCanvas(interval: 1.0 / 30) { gc, size in
            // L over R: two rows of LEDs, 2 pt high, 2 pt apart
            let rowH = max(0, (size.height - 2) / 2)
            for (r, level) in [left(), right()].enumerated() {
                let db = 20 * log10(max(Double(level), 1e-5)) + 6
                let n = XoneMeter.steps16.count, gap: CGFloat = 2
                let segW = (size.width - gap * CGFloat(n - 1)) / CGFloat(n)
                for (i, st) in XoneMeter.steps16.enumerated() {
                    let c = st >= 8 ? V.red : st >= 3 ? V.amber : V.green
                    let rect = CGRect(x: CGFloat(i) * (segW + gap), y: CGFloat(r) * (rowH + 2), width: segW, height: rowH)
                    gc.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(db >= st ? c : c.opacity(0.12)))
                }
            }
        }
        .frame(width: 170, height: 6)        // L over R, two 2 pt lines
        .help("Master level (L / R)")
    }
}
