import SwiftUI
import QuartzCore

/// Off in snapshot renders (ImageRenderer can't draw AppKit views); on in the app.
nonisolated(unsafe) var layerIsolation = true
/// Set by `--snapshot`: no MIDI, no audio output.
nonisolated(unsafe) var snapshotMode = false

// MARK: - Drawing that works in a SwiftUI Canvas and in a plain AppKit view

enum Paint { case color(Color) }

protocol Painter {
    func fill(_ path: Path, with paint: Paint)
    /// Fill with a soft shadow of the same colour (the meters' glow setting).
    func fill(_ path: Path, with paint: Paint, glow: Color, radius: CGFloat)
    /// A small label, its left edge at `point.x` and centred on `point.y`.
    func label(_ s: String, size: CGFloat, color: Color, at point: CGPoint)
    /// A readout value centred in `rect`, shrunk down to `minScale` if it doesn't fit.
    func readout(_ s: String, size: CGFloat, light: Bool, color: Color, in rect: CGRect, minScale: CGFloat)
    /// Runs `body` with the origin moved by (dx, dy).
    func translated(_ dx: CGFloat, _ dy: CGFloat, _ body: (Self) -> Void)
}

extension GraphicsContext: Painter {
    func fill(_ path: Path, with paint: Paint) {
        guard case .color(let c) = paint else { return }
        fill(path, with: GraphicsContext.Shading.color(c), style: FillStyle())
    }
    func fill(_ path: Path, with paint: Paint, glow: Color, radius: CGFloat) {
        var g = self
        g.addFilter(.shadow(color: glow, radius: radius))
        g.fill(path, with: paint)
    }
    func label(_ s: String, size: CGFloat, color: Color, at point: CGPoint) {
        draw(Text(s).font(V.font(size)).foregroundColor(color), at: point, anchor: .leading)
    }
    func readout(_ s: String, size: CGFloat, light: Bool, color: Color, in rect: CGRect, minScale: CGFloat) {
        draw(Text(s).font(V.font(size, light: light)).monospacedDigit().foregroundColor(color),
             at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
    }
    func translated(_ dx: CGFloat, _ dy: CGFloat, _ body: (GraphicsContext) -> Void) {
        var g = self
        g.translateBy(x: dx, y: dy)
        body(g)
    }
}

/// Core Graphics version, used by `LiveCanvas` in the app.
struct CGPainter: Painter {
    let ctx: CGContext
    func fill(_ path: Path, with paint: Paint) {
        guard case .color(let c) = paint else { return }
        ctx.addPath(path.cgPath)
        ctx.setFillColor(NSColor(c).cgColor)
        ctx.fillPath()
    }
    func fill(_ path: Path, with paint: Paint, glow: Color, radius: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: radius * 2, color: NSColor(glow).cgColor)
        fill(path, with: paint)
        ctx.restoreGState()
    }
    func label(_ s: String, size: CGFloat, color: Color, at point: CGPoint) {
        let font = Self.font(size, light: false, mono: false)
        let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(color)])
        let h = font.ascender - font.descender
        str.draw(at: CGPoint(x: point.x, y: point.y - h / 2 - 1))     // -1: where SwiftUI puts the line
    }
    func readout(_ s: String, size: CGFloat, light: Bool, color: Color, in rect: CGRect, minScale: CGFloat) {
        var font = Self.font(size, light: light, mono: true)
        var str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(color)])
        let w = str.size().width
        if w > rect.width, w > 0 {
            font = Self.font(size * max(minScale, rect.width / w), light: light, mono: true)
            str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(color)])
        }
        let sz = str.size(), h = font.ascender - font.descender
        str.draw(at: CGPoint(x: rect.midX - sz.width / 2, y: rect.midY - h / 2 - 1))
    }

    func translated(_ dx: CGFloat, _ dy: CGFloat, _ body: (CGPainter) -> Void) {
        ctx.saveGState()
        ctx.translateBy(x: dx, y: dy)
        body(self)
        ctx.restoreGState()
    }

    nonisolated(unsafe) private static var fonts: [String: NSFont] = [:]
    static func font(_ size: CGFloat, light: Bool, mono: Bool) -> NSFont {
        let key = "\(size)-\(light)-\(mono)"
        if let f = fonts[key] { return f }
        var f = NSFont(name: light ? "Lato-Light" : "Lato-Regular", size: size) ?? .systemFont(ofSize: size)
        if mono {
            let d = f.fontDescriptor.addingAttributes([.featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
            f = NSFont(descriptor: d, size: size) ?? f
        }
        fonts[key] = f
        return f
    }
}

// MARK: - Live canvas

/// A plain AppKit view that repaints itself on a timer (or every display frame when `interval` is nil).
/// Constantly moving things (scrolling waveforms, meters, clocks) draw here: repainting it never makes
/// SwiftUI lay out the window again. Inside SwiftUI every such update re-measured the whole window,
/// which is what made the app lag. Mouse events pass through to the SwiftUI view behind it.
final class LiveCanvasView: NSView {
    var paint: (any Painter, CGSize) -> Void = { _, _ in }
    var interval: Double? { didSet { if interval != oldValue { restart() } } }
    private var link: CADisplayLink?
    private var timer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }

    private func restart() {
        link?.invalidate(); link = nil
        timer?.invalidate(); timer = nil
        guard window != nil else { return }
        if let interval {
            let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.needsDisplay = true }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            let l = displayLink(target: self, selector: #selector(frame(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    @objc private func frame(_ l: CADisplayLink) { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        paint(CGPainter(ctx: ctx), bounds.size)
    }

    deinit { link?.invalidate(); timer?.invalidate() }
}

struct LiveCanvas: View {
    /// Seconds between repaints; nil repaints every display frame.
    var interval: Double?
    let draw: (any Painter, CGSize) -> Void

    var body: some View {
        if layerIsolation {
            LiveCanvasRep(interval: interval, draw: draw)
        } else {
            TimelineView(.periodic(from: .now, by: interval ?? 1.0 / 60)) { _ in
                Canvas { gc, size in draw(gc, size) }
            }
        }
    }
}

private struct LiveCanvasRep: NSViewRepresentable {
    var interval: Double?
    let draw: (any Painter, CGSize) -> Void
    func makeNSView(context: Context) -> LiveCanvasView {
        let v = LiveCanvasView(frame: .zero)
        v.paint = draw
        v.interval = interval
        return v
    }
    func updateNSView(_ v: LiveCanvasView, context: Context) {
        v.paint = draw
        v.interval = interval
        v.needsDisplay = true
    }
}

// MARK: - Window content

/// A plain box holding the app's hosting view. The window's own hosting view otherwise re-measured the
/// whole app on every frame to keep its size limits current; it only sees this box, which never
/// changes size itself.
final class LayerBox: NSView {
    init(_ host: NSView) {
        super.init(frame: .zero)
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override func invalidateIntrinsicContentSize() {}
}

struct IsolatedHost<Content: View>: NSViewRepresentable {
    let content: Content
    func makeNSView(context: Context) -> LayerBox {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        return LayerBox(host)
    }
    func updateNSView(_ v: LayerBox, context: Context) {}
    func sizeThatFits(_ p: ProposedViewSize, nsView: LayerBox, context: Context) -> CGSize? {
        CGSize(width: p.width ?? 1500, height: p.height ?? 900)
    }
}
