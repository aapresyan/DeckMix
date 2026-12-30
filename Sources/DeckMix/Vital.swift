import SwiftUI

/// Vital's default skin (mtytel/vital default.vitalskin) + Radix 9-step colours for the few
/// things that need a colour of their own (decks, hot cues, play/cue, meters).
enum V {
    static func hex(_ v: UInt32, _ a: Double = 1) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255, opacity: a)
    }

    // Vital's skin layout, darkened
    static let background = hex(0x0E1012)
    static let body = hex(0x181B1E)
    static let headingBg = hex(0x131518)
    static let bodyText = hex(0xC9CCCD)
    static let headingText = hex(0xD6D8D9)
    static let border = Color.white.opacity(0.05)
    static let labelBg = hex(0x22262A)
    static let textComponentBg = hex(0x0F1113)
    static let widgetBg = hex(0x08090B)
    static let popupBg = hex(0x0B0D0F)
    static let rowSelected = Color(white: 0.27)      // selected row in the pane the browse knob is not in
    static let rotaryBody = hex(0x0C0E10)
    static let rotaryBorder = hex(0x2A2E32)
    static let arcUnselected = hex(0x2A2E32)
    /// The app's main colour (selectable, blue by default).
    static var primary: Color { Accent.current.color }
    static var secondary: Color { Accent.current.color.opacity(0.4) }
    static let iconOff = hex(0x7C8085)
    static let iconOffHover = hex(0xA4A7AA)
    static let linearSlider = hex(0x6E7277)
    static let sliderUnselected = hex(0x0B0D0F)
    static let powerOff = hex(0x3A3E42)
    static let uiButton = hex(0x6E7277)
    static let uiButtonText = hex(0x0B0B0B)
    static let lighten = Color.white.opacity(0x22 / 255.0)
    static let shadow = Color.black.opacity(0.6)
    static let buttonFace = hex(0x1A1D20)        // physical button face

    static let rounding: CGFloat = 4               // Body Rounding (every box, button and fader)
    static let widgetRounding: CGFloat = 4         // same corners on display wells
    /// Soft light around lit buttons (Settings → glow). Off by default.
    static var glow = UserDefaults.standard.bool(forKey: "glow")
    static let padding: CGFloat = 4                // Padding

    // Radix Colors, step 9 (dark)
    static let blue = hex(0x0090FF)
    static let amber = hex(0xFFC53D)
    static let orange = hex(0xF76B15)
    static let green = hex(0x30A46C)
    static let grass = hex(0x46A758)
    static let red = hex(0xE5484D)
    static let cyan = hex(0x00A2C7)
    static let pink = hex(0xD6409F)
    static let indigo = hex(0x3E63DD)
    static let yellow = hex(0xFFE629)

    static let sky = hex(0x7CE2FE)
    static let violet = hex(0x6E56CF)
    static let teal = hex(0x12A594)
    static let deck = [hex(0xC9CCCD), hex(0xC9CCCD), hex(0xC9CCCD), hex(0xC9CCCD)]   // decks are neutral
    static let hotCue = [red, cyan, grass, pink, green, orange, indigo, yellow]

    static func font(_ size: CGFloat, light: Bool = false) -> Font {
        .custom(light ? "Lato-Light" : "Lato-Regular", size: size)
    }
}

// MARK: - Containers

/// A Vital section: Body panel with a title turned sideways on the left and a power dot.
struct VSection<Content: View>: View {
    let title: String
    var accent: Color = V.primary
    var power: Bool? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(V.padding + 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(V.body)
            .clipShape(RoundedRectangle(cornerRadius: V.rounding))
    }
}

/// Dark rounded display area (Widget Background).
struct VWell<Content: View>: View {
    var rounding: CGFloat = V.widgetRounding
    @ViewBuilder var content: () -> Content
    var body: some View {
        content()
            .background(V.widgetBg)
            .clipShape(RoundedRectangle(cornerRadius: rounding))
    }
}

/// Vital "text component": a big light value on a dark box with its caption on a strip below.
struct VReadout<Value: View>: View {
    let label: String
    var valueColor: Color = .white
    var caption = true          // false: the value alone, for low rows
    @ViewBuilder var value: () -> Value
    var body: some View {
        VStack(spacing: 0) {
            value()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(V.textComponentBg)
            if caption {
                Text(label)
                    .font(V.font(10))
                    .foregroundStyle(V.bodyText)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
                    .frame(height: 16)
                    .background(V.labelBg)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: V.rounding))
    }
}

// MARK: - Controls

/// Vital rotary knob: dark body with border, grey arc track, coloured value arc, white hand.
/// The caption sits on a rounded label pill and shows the value while dragging.
struct VKnob: View {
    @Binding var value: Double
    var label: String
    var arc: Color = V.primary
    var size: CGFloat = 32
    var bipolar = false
    /// When set, clicking the name kills the band (jumps here) and clicking again restores it.
    var killValue: Double? = nil
    var defaultValue = 0.5
    var readout: String? = nil
    var pill = true
    /// When set, the name sits to the left of the knob in a column this wide (compact mixer rows).
    var sideLabel: CGFloat? = nil
    /// rekordbox look: the knob's bottom is cut flat under the arc's gap and the name sits right under it.
    var cut = false
    /// Hide the name (the top bar's MASTER knob: its tooltip names it).
    var showName = true
    @State private var start: Double?
    @State private var dragging = false
    @State private var beforeKill: Double?

    private func angle(_ v: Double) -> Angle { .degrees(-225 + 270 * v) }

    var body: some View {
        if !showName {
            knob
        } else if let w = sideLabel {
            HStack(spacing: 5) {
                name.frame(width: w, alignment: .trailing)
                knob
            }
        } else if cut {
            VStack(spacing: 0) {
                knob.frame(height: size * 0.86, alignment: .top).clipped()
                name
            }
        } else {
            VStack(spacing: pill ? 3 : 1) { knob; name }
        }
    }

    private var knob: some View {
            ZStack {
                let r = size / 2
                let arcR = r * 0.78
                let lw = max(2.4, size * 0.085)
                // dark body with a thin border; the arc sits inside it, like Vital's knobs
                Circle().fill(V.rotaryBody)
                Circle().stroke(V.rotaryBorder.opacity(0.6), lineWidth: 1)
                Path { p in
                    p.addArc(center: CGPoint(x: r, y: r), radius: arcR, startAngle: angle(0), endAngle: angle(1), clockwise: false)
                }
                .stroke(V.arcUnselected, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                Path { p in
                    let from = bipolar ? 0.5 : 0
                    p.addArc(center: CGPoint(x: r, y: r), radius: arcR,
                             startAngle: angle(min(from, value)), endAngle: angle(max(from, value)), clockwise: false)
                }
                .stroke(arc, style: StrokeStyle(lineWidth: lw, lineCap: .round))
                // white hand from the middle out to the arc
                Path { p in
                    let a = angle(value).radians
                    p.move(to: CGPoint(x: r + cos(a) * r * 0.22, y: r + sin(a) * r * 0.22))
                    p.addLine(to: CGPoint(x: r + cos(a) * arcR * 0.98, y: r + sin(a) * arcR * 0.98))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: max(2, size * 0.07), lineCap: .round))
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .onTapGesture(count: 2) { value = defaultValue }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    if start == nil { start = value; dragging = true }
                    var v = min(1, max(0, start! - Double(g.translation.height) / 170))
                    if bipolar && abs(v - 0.5) < 0.012 { v = 0.5 }   // centre detent
                    value = v
                }
                .onEnded { _ in start = nil; dragging = false })
    }

    @ViewBuilder private var name: some View {
            let killed = killValue != nil && abs(value - (killValue ?? -1)) < 0.001
            Text(dragging && readout != nil ? readout! : label)
                .font(V.font(cut ? 9 : 10))
                .foregroundStyle(killed ? V.red : (dragging ? .white : V.bodyText))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, pill ? 7 : 0)
                .frame(height: pill ? 16 : (cut ? 11 : 12))
                .background(RoundedRectangle(cornerRadius: V.rounding).fill(pill ? V.labelBg : .clear))
                .contentShape(Rectangle())
                .onTapGesture {
                    guard let k = killValue else { return }
                    if killed { value = beforeKill ?? defaultValue; beforeKill = nil }
                    else { beforeKill = value; value = k }
                }
                .help(killValue != nil ? "Click to kill \(label), click again to bring it back" : "")
    }
}

/// Vital linear slider: dark rounded track, filled part, white pill thumb.
struct VSlider: View {
    @Binding var value: Double          // 0 bottom/left ... 1 top/right
    var vertical = true
    var fill: Color = V.linearSlider
    var fromCentre = false
    var defaultValue: Double? = nil

    var body: some View {
        GeometryReader { g in
            let len = vertical ? g.size.height : g.size.width
            let thumbLen: CGFloat = 10, thickness: CGFloat = 2
            let travel = len - thumbLen
            let pos = CGFloat(value) * travel + thumbLen / 2
            let a = fromCentre ? len / 2 : thumbLen / 2
            ZStack {
                RoundedRectangle(cornerRadius: 1.5).fill(V.sliderUnselected)
                    .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
                    .padding(vertical ? .vertical : .horizontal, thumbLen / 2)
                if vertical {
                    RoundedRectangle(cornerRadius: 1.5).fill(fill)
                        .frame(width: thickness, height: abs(pos - a))
                        .position(x: g.size.width / 2, y: len - (pos + a) / 2)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white)
                        .frame(width: 20, height: thumbLen * 0.7)
                        .position(x: g.size.width / 2, y: len - pos)
                } else {
                    RoundedRectangle(cornerRadius: 1.5).fill(fill)
                        .frame(width: abs(pos - a), height: thickness)
                        .position(x: (pos + a) / 2, y: g.size.height / 2)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white)
                        .frame(width: thumbLen * 0.7, height: 20)
                        .position(x: pos, y: g.size.height / 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { if let d = defaultValue { value = d } }
            .gesture(DragGesture(minimumDistance: 0).onChanged { e in
                let p = vertical ? len - e.location.y : e.location.x
                value = min(1, max(0, Double((p - thumbLen / 2) / travel)))
            })
        }
    }
}

/// Vital text button: dark box, grey label; "on" lights the label (or fills, for action buttons).
struct VButton: View {
    let title: String
    var on = false
    var color: Color = V.primary
    var filled = false
    var width: CGFloat? = nil
    var height: CGFloat = 22
    var fontSize: CGFloat = 11
    var hPad: CGFloat = 8
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(V.font(fontSize))
                .foregroundStyle(filled && on ? V.uiButtonText : (on ? color : (hover ? V.iconOffHover : V.iconOff)))
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, hPad)
                .frame(width: width, height: height)
                .frame(maxWidth: width == nil ? .infinity : nil)
                .background(RoundedRectangle(cornerRadius: V.rounding).fill(filled && on ? color : V.textComponentBg))
                .overlay(RoundedRectangle(cornerRadius: V.rounding).fill(hover ? V.lighten.opacity(0.5) : .clear))
        }
        .buttonStyle(VPressStyle())
        .onHover { hover = $0 }
    }
}

struct VPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Thin vertical meter in a well (Vital meters are slim bars).
struct VMeter: View {
    let level: () -> Float
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30)) { _ in
            let db = 20 * log10(max(Double(level()), 1e-5))
            let f = CGFloat(max(0, min(1, (db + 48) / 48)))
            GeometryReader { g in
                ZStack(alignment: .bottom) {
                    Capsule().fill(V.widgetBg)
                    Capsule().fill(db > -1 ? V.red : db > -9 ? V.amber : V.green)
                        .frame(height: max(0, g.size.height * f))
                }
            }
        }
        .frame(width: 5)
    }
}

/// Main colour choices (Radix Colors step 9).
enum Accent: String, CaseIterable {
    case blue = "Blue", violet = "Violet", teal = "Teal", green = "Green", amber = "Amber",
         orange = "Orange", red = "Red", pink = "Pink", cyan = "Cyan"
    nonisolated(unsafe) static var current: Accent = Accent(rawValue: UserDefaults.standard.string(forKey: "accent") ?? "") ?? .blue
    var color: Color {
        switch self {
        case .blue: return V.blue
        case .violet: return V.hex(0x8E4EC6)
        case .teal: return V.hex(0x12A594)
        case .green: return V.green
        case .amber: return V.amber
        case .orange: return V.orange
        case .red: return V.red
        case .pink: return V.pink
        case .cyan: return V.cyan
        }
    }
}

extension View {
    /// A lit button's soft light, only when the glow setting is on.
    func glow(_ color: Color, _ on: Bool, radius: CGFloat = 2, opacity: Double = 0.15) -> some View {
        shadow(color: on && V.glow ? color.opacity(opacity) : .clear, radius: radius)
    }
}

extension Color {
    /// The small step down CUE and PLAY got: about 8 % less bright, same hue.
    var dulled: Color {
        guard let c = NSColor(self).usingColorSpace(.deviceRGB) else { return self }
        return Color(hue: Double(c.hueComponent), saturation: Double(c.saturationComponent),
                     brightness: Double(c.brightnessComponent) * 0.92, opacity: Double(c.alphaComponent))
    }
}
