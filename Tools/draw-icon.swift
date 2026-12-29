import SwiftUI

// Draws the TTYrant icon, a prompt and a crowned cursor, at 1024 points and
// writes it as a PNG: swift Tools/draw-icon.swift icon.png
// Tools/make-icon.sh runs it and makes App/Assets.car from the result.
let size = 1024
let out = CommandLine.arguments[1]
// With --full-bleed the artwork fills the whole square, with no rounded
// body, margin or shadow: the system cuts an app's icon to its own shape,
// and shrinks one that arrives with a shape already cut onto a plate.
let fullBleed = CommandLine.arguments.contains("--full-bleed")
// With --framed the rounded body has a white line around it, to show on a dark Dock.
// Full-bleed artwork always has the line, on the shape that the system cuts.
let framed = CommandLine.arguments.contains("--framed")
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let context = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

// The body: the Mac icon's rounded square, 824 points inside the 1024 canvas.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = fullBleed ? NSBezierPath(rect: body) : NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)

if fullBleed {
    // Everything below is drawn for the 824 point body; blow it up to the canvas.
    context.translateBy(x: 512, y: 512)
    context.scaleBy(x: 1024.0 / 824, y: 1024.0 / 824)
    context.translateBy(x: -512, y: -512)
} else {
    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.45).cgColor)
    color(0x17191d).setFill()
    shape.fill()
    context.restoreGState()
}

NSGradient(colors: [color(0x2b2e36), color(0x17191d), color(0x101114)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
    .draw(in: shape, angle: -90)

// A glow behind the crown, so the dark body is not flat.
context.saveGState()
shape.addClip()
let glow = NSGradient(colors: [color(0xff9f0a, 0.20), color(0xff9f0a, 0)])!
glow.draw(
    fromCenter: NSPoint(x: 640, y: 560), radius: 0, toCenter: NSPoint(x: 640, y: 560), radius: 420,
    options: [])
context.restoreGState()

// A hairline of light along the edge, or the frame.
let width: CGFloat = framed || fullBleed ? 12 : 6
if fullBleed {
    // The radius is measured from what macOS 27 draws. The white goes on to the edge of the
    // canvas, so that the cut leaves nothing dark outside the line where the two differ.
    let cut = Path(roundedRect: body, cornerRadius: 213, style: .continuous).cgPath
    context.setFillColor(.white)
    context.addRect(body)
    context.addPath(cut)
    context.fillPath(using: .evenOdd)
    context.setStrokeColor(.white)
    context.setLineWidth(width * 2)
    context.addPath(cut)
    context.strokePath()
} else {
    let edge = NSBezierPath(
        roundedRect: body.insetBy(dx: width / 2, dy: width / 2), xRadius: 186 - width / 2, yRadius: 186 - width / 2)
    edge.lineWidth = width
    color(0xffffff, framed ? 1 : 0.08).setStroke()
    edge.stroke()
}

// The prompt.
let chevron = NSBezierPath()
chevron.move(to: NSPoint(x: 250, y: 590))
chevron.line(to: NSPoint(x: 420, y: 440))
chevron.line(to: NSPoint(x: 250, y: 290))
chevron.lineWidth = 76
chevron.lineCapStyle = .round
chevron.lineJoinStyle = .round
color(0xe4e6ec).setStroke()
chevron.stroke()

// The cursor, wearing the crown.
let block = NSBezierPath(roundedRect: NSRect(x: 540, y: 252, width: 200, height: 300), xRadius: 22, yRadius: 22)
NSGradient(colors: [color(0xffb43a), color(0xff8a00)])!.draw(in: block, angle: -90)

let crown = NSBezierPath()
crown.move(to: NSPoint(x: 516, y: 592))
crown.line(to: NSPoint(x: 500, y: 756))
crown.line(to: NSPoint(x: 580, y: 688))
crown.line(to: NSPoint(x: 640, y: 800))
crown.line(to: NSPoint(x: 700, y: 688))
crown.line(to: NSPoint(x: 780, y: 756))
crown.line(to: NSPoint(x: 764, y: 592))
crown.close()
crown.lineJoinStyle = .round
crown.lineWidth = 28
NSGradient(colors: [color(0xffe27a), color(0xffc21a)])!.draw(in: crown, angle: -90)
color(0xffd24a).setStroke()
context.saveGState()
crown.stroke()
context.restoreGState()
for x in [500.0, 640.0, 780.0] {
    let y = x == 640 ? 800.0 : 756.0
    color(0xfff0b0).setFill()
    NSBezierPath(ovalIn: NSRect(x: x - 24, y: y - 24, width: 48, height: 48)).fill()
}

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
