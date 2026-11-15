// Draws DeckMix's app icon (1024 px): dark rounded tile, a Vital-style knob arc in blue with a
// white hand, and a short rekordbox-style RGB waveform underneath.
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext
func rgb(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: a)
}
// tile (macOS icon grid: 824 px tile with ~185 px corner radius, centred)
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.45))
ctx.addPath(CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil))
ctx.setFillColor(rgb(0x181B1E)); ctx.fillPath()
ctx.setShadow(offset: .zero, blur: 0, color: nil)
ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
ctx.setStrokeColor(rgb(0xFFFFFF, 0.06)); ctx.setLineWidth(4); ctx.strokePath()

// knob
let c = CGPoint(x: 512, y: 590)
let r: CGFloat = 230
ctx.setFillColor(rgb(0x0C0E10))
ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
ctx.setStrokeColor(rgb(0x2A2E32)); ctx.setLineWidth(5)
ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
let arcR = r * 0.78
func ang(_ v: CGFloat) -> CGFloat { (225 - 270 * v) * .pi / 180 }   // CG: counter-clockwise, y up
ctx.setLineCap(.round); ctx.setLineWidth(30)
ctx.setStrokeColor(rgb(0x2A2E32))
ctx.addArc(center: c, radius: arcR, startAngle: ang(0), endAngle: ang(1), clockwise: true); ctx.strokePath()
ctx.setStrokeColor(rgb(0x0090FF))
ctx.addArc(center: c, radius: arcR, startAngle: ang(0), endAngle: ang(0.72), clockwise: true); ctx.strokePath()
let a = ang(0.72)
ctx.setStrokeColor(rgb(0xFFFFFF)); ctx.setLineWidth(24)
ctx.move(to: CGPoint(x: c.x + cos(a) * r * 0.2, y: c.y + sin(a) * r * 0.2))
ctx.addLine(to: CGPoint(x: c.x + cos(a) * arcR * 0.98, y: c.y + sin(a) * arcR * 0.98)); ctx.strokePath()

// RGB waveform strip
let colors: [UInt32] = [0xE5484D, 0xF2878A, 0xD6409F, 0x7CE2FE, 0x00A2C7, 0x46A758, 0xE5484D, 0xC9CCCD, 0x7CE2FE, 0xD6409F, 0x46A758, 0xF2878A, 0x00A2C7, 0xE5484D]
let heights: [CGFloat] = [0.5, 0.9, 0.6, 0.35, 0.8, 0.55, 1.0, 0.45, 0.7, 0.95, 0.5, 0.65, 0.4, 0.85]
let baseY: CGFloat = 255, maxH: CGFloat = 70
let w: CGFloat = 26, gap: CGFloat = 12
let total = CGFloat(colors.count) * (w + gap) - gap
var x = 512 - total / 2
ctx.setLineCap(.butt)
for (i, col) in colors.enumerated() {
    let h = heights[i] * maxH
    ctx.setFillColor(rgb(col))
    ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: baseY - h, width: w, height: h * 2), cornerWidth: 8, cornerHeight: 8, transform: nil))
    ctx.fillPath()
    x += w + gap
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
