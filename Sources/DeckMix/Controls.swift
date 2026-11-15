import SwiftUI

enum Theme {
    static let bg = Color(red: 0.055, green: 0.058, blue: 0.066)
    static let panel = Color(red: 0.095, green: 0.1, blue: 0.112)
    static let panel2 = Color(red: 0.13, green: 0.135, blue: 0.15)
    static let line = Color.white.opacity(0.08)
    static let text2 = Color.white.opacity(0.55)
    static let deck = [Color(red: 0.25, green: 0.62, blue: 1.0), Color(red: 1.0, green: 0.55, blue: 0.2)]
    static let cue = Color(red: 1.0, green: 0.6, blue: 0.1)
    static let play = Color(red: 0.25, green: 0.85, blue: 0.4)
    // CDJ-3000 hot cue colours A-H
    static let hot: [Color] = [
        Color(red: 0.93, green: 0.2, blue: 0.27), Color(red: 0.18, green: 0.72, blue: 0.95),
        Color(red: 0.4, green: 0.85, blue: 0.3), Color(red: 0.88, green: 0.5, blue: 0.85),
        Color(red: 0.25, green: 0.85, blue: 0.45), Color(red: 1.0, green: 0.6, blue: 0.12),
        Color(red: 0.25, green: 0.42, blue: 1.0), Color(red: 0.95, green: 0.85, blue: 0.2),
    ]
    // Xone-style knob caps per band
    static let band: [Color] = [
        Color(red: 0.95, green: 0.95, blue: 0.95),   // HIGH
        Color(red: 0.35, green: 0.8, blue: 0.95),    // HI MID
        Color(red: 0.4, green: 0.9, blue: 0.5),      // LO MID
        Color(red: 0.95, green: 0.35, blue: 0.35),   // LOW
    ]
}

/// Rotary knob: drag up/down, double-click to centre.
struct Knob: View {
    @Binding var value: Double
    var label: String
    var color: Color = .white
    var size: CGFloat = 34
    var bipolar = true
    var defaultValue = 0.5
    var detail: String? = nil
    @State private var start: Double?

    private func angle(_ v: Double) -> Angle { .degrees(-225 + 270 * v) }

    var body: some View {
        VStack(spacing: 1) {
            ZStack {
                Circle().fill(Theme.panel2)
                Circle().stroke(Color.black.opacity(0.6), lineWidth: 1)
                Path { p in
                    p.addArc(center: CGPoint(x: size / 2, y: size / 2), radius: size / 2 - 2,
                             startAngle: angle(0), endAngle: angle(1), clockwise: false)
                }.stroke(Color.white.opacity(0.1), lineWidth: 3)
                Path { p in
                    let from = bipolar ? 0.5 : 0.0
                    p.addArc(center: CGPoint(x: size / 2, y: size / 2), radius: size / 2 - 2,
                             startAngle: angle(min(from, value)), endAngle: angle(max(from, value)), clockwise: false)
                }.stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                Rectangle().fill(color)
                    .frame(width: 2, height: size * 0.32)
                    .offset(y: -size * 0.2)
                    .rotationEffect(angle(value) + .degrees(90))
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .onTapGesture(count: 2) { value = defaultValue }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    if start == nil { start = value }
                    value = min(1, max(0, start! - Double(g.translation.height) / 160))
                }
                .onEnded { _ in start = nil })
            Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.text2)
                .lineLimit(1).fixedSize()
            if let detail {
                Text(detail).font(.system(size: 8).monospacedDigit()).foregroundStyle(Theme.text2.opacity(0.8))
                    .lineLimit(1).fixedSize()
            }
        }
    }
}

/// Vertical fader. `value` 0 (bottom) ... 1 (top).
struct VFader: View {
    @Binding var value: Double
    var color: Color = .white
    var centreMark = false
    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height, capH: CGFloat = 16
            let travel = h - capH
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.7))
                    .frame(width: 4).frame(maxWidth: .infinity, maxHeight: .infinity)
                if centreMark {
                    Rectangle().fill(Color.white.opacity(0.3)).frame(width: 18, height: 1)
                        .offset(y: travel / 2 + capH / 2)
                }
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Color(white: 0.75), Color(white: 0.45)], startPoint: .top, endPoint: .bottom))
                    .overlay(Rectangle().fill(color).frame(height: 2))
                    .frame(width: 30, height: capH)
                    .offset(y: travel * (1 - value))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let y = g.location.y - capH / 2
                value = min(1, max(0, 1 - Double(y / travel)))
            })
        }
    }
}

/// Segmented level meter reading a live value.
struct Meter: View {
    let level: () -> Float
    var segments = 15
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30)) { _ in
            let db = 20 * log10(max(Double(level()), 1e-5))
            let lit = Int(((db + 42) / 42 * Double(segments)).rounded())
            VStack(spacing: 1.5) {
                ForEach((0..<segments).reversed(), id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(i < lit ? color(i) : Color.white.opacity(0.07))
                }
            }
        }
        .frame(width: 6)
    }
    private func color(_ i: Int) -> Color {
        i >= segments - 1 ? .red : i >= segments - 4 ? .orange : Color(red: 0.3, green: 0.9, blue: 0.4)
    }
}

/// Button that reports press and release (for CUE and hot cues).
struct PressButton<Label: View>: View {
    var down: () -> Void
    var up: () -> Void = {}
    @ViewBuilder var label: () -> Label
    @State private var pressed = false
    var body: some View {
        label()
            .environment(\.physPressed, pressed)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !pressed { pressed = true; down() } }
                .onEnded { _ in pressed = false; up() })
    }
}

// MARK: - Physical 2D buttons

private struct PhysPressedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var physPressed: Bool {
        get { self[PhysPressedKey.self] }
        set { self[PhysPressedKey.self] = newValue }
    }
}

/// A hardware button drawn flat: solid face, crisp highlight on the top rim, dark rim below,
/// and a lip under it. Pressing pushes the face down onto the lip.
struct PhysicalFace<S: InsettableShape>: ViewModifier {
    let shape: S
    var base: Color = Color(white: 0.14)
    var depth: CGFloat = 3
    @Environment(\.physPressed) private var pressed

    private static var topHalf: LinearGradient {
        LinearGradient(stops: [.init(color: .white, location: 0), .init(color: .white, location: 0.45),
                               .init(color: .clear, location: 0.451), .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }
    private static var bottomHalf: LinearGradient {
        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.549),
                               .init(color: .white, location: 0.55), .init(color: .white, location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }

    func body(content: Content) -> some View {
        content
            .background(shape.fill(pressed ? base.opacity(0.9) : base))
            .overlay(shape.strokeBorder(Color.white.opacity(pressed ? 0.07 : 0.2), lineWidth: 1).mask(Self.topHalf))
            .overlay(shape.strokeBorder(Color.black.opacity(0.55), lineWidth: 1).mask(Self.bottomHalf))
            .overlay(shape.stroke(Color.black, lineWidth: 1))
            .offset(y: pressed ? depth - 0.5 : 0)
            .background(
                ZStack {
                    shape.fill(Color.black).offset(y: depth + 0.5)
                    shape.fill(Color(white: 0.05)).offset(y: depth - 0.5)
                }
            )
    }
}

extension View {
    func physical<S: InsettableShape>(_ shape: S, base: Color = Color(white: 0.14), depth: CGFloat = 3) -> some View {
        modifier(PhysicalFace(shape: shape, base: base, depth: depth))
    }
}

/// Button style that feeds the pressed state to `.physical(...)` faces inside the label.
struct PhysicalButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.physPressed, configuration.isPressed)
    }
}

struct SmallButton: View {
    let title: String
    var active = false
    var color: Color = .white
    var width: CGFloat? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(active ? Color.black : Color.white.opacity(0.85))
                .frame(width: width, height: 22)
                .frame(minWidth: 30)
                .padding(.horizontal, 4)
                .physical(RoundedRectangle(cornerRadius: 3), base: active ? color : Color(white: 0.16), depth: 2)
        }
        .buttonStyle(PhysicalButtonStyle())
    }
}
