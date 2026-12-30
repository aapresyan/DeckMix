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
        if env["SNAP_SPLIT"] != nil {               // as with two controllers plugged in
            app.controllerNames = ["DDJ-400", "DDJ-FLX4"]
            app.deckCount = 4
            app.fx[1].target = .ch2; app.fx[1].mode = .hpf; app.fx[1].freq = 0.4; app.fx[1].send = 0.5
            app.mixer.cueMix2 = 0.6
            app.fx[1].type = .pingPong
        }
        if env["SNAP_SELECT"] != nil {
            for (i, b) in app.library.browsers.enumerated() { b.selectedTrackID = b.visibleTracks.dropFirst(2 + i).first?.id }
            app.library.browsers[1].browseOnPlaylists = env["SNAP_SELECT"] == "2"
        }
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
        let snapH = CGFloat(Double(env["SNAP_H"] ?? "600") ?? 600)
        let view = VStack(spacing: V.padding) {
            TopBar()
            DeckArea(windowHeight: snapH)
            if env["SNAP_BROWSER"] != nil { BrowserArea() } else { Spacer(minLength: 0) }
        }
        .padding(V.padding)
        .background(V.background)
        .foregroundStyle(V.bodyText)
        .font(V.font(12))
        .frame(width: CGFloat(Double(ProcessInfo.processInfo.environment["SNAP_W"] ?? "1500") ?? 1500), height: snapH)
        .environment(app)
        .preferredColorScheme(.dark)
        if env["SNAP_LIVE"] != nil {
            _ = NSApplication.shared
            let w = CGFloat(Double(env["SNAP_W"] ?? "1500") ?? 1500)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: w, height: snapH)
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
            let r = ImageRenderer(content: HStack(alignment: .top) { ReverbPanel(unit: 0); ReverbPanel(unit: 1) }.environment(app).background(V.body).preferredColorScheme(.dark))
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
