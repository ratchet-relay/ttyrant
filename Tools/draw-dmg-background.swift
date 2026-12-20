import AppKit

// Draws the background of the disk image's window, 640 by 400 points, as a PNG at the
// given scale: swift Tools/draw-dmg-background.swift out.png [2]
// Tools/make-dmg.sh draws it at 1x and 2x and lays the app and the Applications link
// over it; the places here match the icon places there.
let width = 640.0
let height = 400.0
let out = CommandLine.arguments[1]
let scale = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2]) ?? 1 : 1

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
    bitsPerPixel: 0)!
rep.size = NSSize(width: width, height: height)
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let context = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

/// Finder places icons from the top left; drawing goes from the bottom left.
func flipped(_ y: Double) -> Double { height - y }

// The icon's own dark: lighter at the top, as its body is.
let all = NSRect(x: 0, y: 0, width: width, height: height)
NSGradient(colors: [color(0x2b2e36), color(0x17191d), color(0x101114)], atLocations: [0, 0.6, 1], colorSpace: .sRGB)!
    .draw(in: all, angle: -90)

// A low orange glow behind the arrow, as the icon has behind its cursor.
let iconY = flipped(180)
let glow = NSGradient(colors: [color(0xff9f0a, 0.13), color(0xff9f0a, 0)])!
glow.draw(fromCenter: NSPoint(x: 320, y: iconY), radius: 0, toCenter: NSPoint(x: 320, y: iconY), radius: 230, options: [])

// The arrow from the app (centered at x 170) to Applications (x 470), in the cursor's orange.
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 262, y: iconY))
arrow.line(to: NSPoint(x: 372, y: iconY))
arrow.move(to: NSPoint(x: 356, y: iconY + 16))
arrow.line(to: NSPoint(x: 376, y: iconY))
arrow.line(to: NSPoint(x: 356, y: iconY - 16))
arrow.lineWidth = 7
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
context.saveGState()
context.addPath(arrow.cgPath)
context.setLineWidth(arrow.lineWidth)
context.setLineCap(.round)
context.setLineJoin(.round)
context.replacePathWithStrokedPath()
context.clip()
NSGradient(colors: [color(0xffb43a), color(0xff8a00)])!.draw(
    in: NSRect(x: 250, y: iconY - 20, width: 140, height: 40), angle: 0)
context.restoreGState()

// Finder draws the icons' names in black over a background picture, whatever the system's
// appearance, so each name sits on a light pill. Finder centers a name 84 points below its
// icon's center; the widths leave room around "TTYrant" and "Applications" at 13 points.
let labelY = flipped(264)
for (x, w) in [(170.0, 92.0), (470.0, 118.0)] {
    let pill = NSBezierPath(
        roundedRect: NSRect(x: x - w / 2, y: labelY - 12, width: w, height: 24), xRadius: 12, yRadius: 12)
    color(0xe4e6ec, 0.92).setFill()
    pill.fill()
}

// What to do, under the icons and their names.
let style = NSMutableParagraphStyle()
style.alignment = .center
let line = NSAttributedString(
    string: "Drag TTYrant to Applications to install it",
    attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: .medium),
        .foregroundColor: color(0xa3a7b0),
        .paragraphStyle: style,
    ])
line.draw(in: NSRect(x: 0, y: flipped(330) - 10, width: width, height: 20))

try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
