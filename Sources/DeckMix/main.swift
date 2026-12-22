import AppKit
import SwiftUI

// `DeckMix --snapshot out.png` draws the decks and mixer to an image (for checking the design).
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let out = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    MainActor.assumeIsolated {
        trackDropEnabled = false
        snapshotMode = true
        let env = ProcessInfo.processInfo.environment
        layerIsolation = env["SNAP_LIVE"] != nil     // SNAP_LIVE: draw through the real window views
        let app = AppModel()
        if env["SNAP_JUMP"] != nil { app.decks[0].padMode = .beatJump }
        if let style = env["SNAP_STYLE"], let s = WaveStyle(rawValue: style) { app.waveStyle = s }
        if let c = env["SNAP_COLOR"], let wc = WaveColor(rawValue: c) { app.waveColor = wc }
        if let path = env["SNAP_TRACK"] {
            var t = Track(url: URL(fileURLWithPath: path), title: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
            t.anlz = env["SNAP_ANLZ"]
            app.decks[0].load(t)
            let until = Date().addingTimeInterval(20)
            while app.decks[0].loading && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            if let p = env["SNAP_PITCH"], let v = Double(p) { app.decks[0].pitch = v }
            app.decks[0].seek(60)
            app.decks[0].p.pointee.position = 60 * app.decks[0].srcRate
        }
        let view = VStack(spacing: V.padding) {
            TopBar()
            VSection(title: "DECKS", power: nil) {
                VStack(spacing: app.deckCount == 4 ? 3 : V.padding) {
                    ForEach(app.decks, id: \.index) { d in VWell { ZoomWaveform(deck: d) } }
                }
            }
            .frame(height: 176)
            HStack(spacing: 6) {
                DeckPanel(deck: app.allDecks[app.side[0]])
                MixerPanel(app: app)
                DeckPanel(deck: app.allDecks[app.side[1]])
            }
            .frame(height: DeckPanel.height)
            Spacer(minLength: 0)
        }
        .padding(V.padding)
        .background(V.background)
        .foregroundStyle(V.bodyText)
        .font(V.font(12))
        .frame(width: CGFloat(Double(ProcessInfo.processInfo.environment["SNAP_W"] ?? "1500") ?? 1500), height: 600)
        .environment(app)
        .preferredColorScheme(.dark)
        if env["SNAP_LIVE"] != nil {
            _ = NSApplication.shared
            let w = CGFloat(Double(env["SNAP_W"] ?? "1500") ?? 1500)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: w, height: 600)
            let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.contentView = host
            win.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            win.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out)
            }
            exit(0)
        }
        if env["SNAP_VERB"] != nil {      // the reverb panel on its own
            let r = ImageRenderer(content: ReverbPanel().environment(app).background(V.body).preferredColorScheme(.dark))
            r.scale = 2
            if let img = r.nsImage, let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t) {
                try? rep.representation(using: .png, properties: [:])?.write(to: out)
            }
            exit(0)
        }
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: out)
        }
    }
    exit(0)
}

NSApplication.shared.setActivationPolicy(.regular)
DeckMixApp.main()
