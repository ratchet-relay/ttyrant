import AppKit

// Draws the artwork of the TTYrant icon, a prompt and a crowned cursor on a clear
// background, at 1024 points and writes it as a PNG: swift Tools/draw-icon.swift artwork.png
// Tools/make-icon.sh runs it. The background is a gradient in App/AppIcon.icon/icon.json.
let size = 1024
let out = CommandLine.arguments[1]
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

// The artwork is laid out for a body of 824 points in the middle of the canvas; blow it
// up to fill the canvas, which the system cuts to the icon's shape.
context.translateBy(x: 512, y: 512)
context.scaleBy(x: 1024.0 / 824, y: 1024.0 / 824)
context.translateBy(x: -512, y: -512)

// A glow behind the crown, so the dark body is not flat.
let glow = NSGradient(colors: [color(0xff9f0a, 0.20), color(0xff9f0a, 0)])!
glow.draw(
    fromCenter: NSPoint(x: 640, y: 560), radius: 0, toCenter: NSPoint(x: 640, y: 560), radius: 420,
    options: [])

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
