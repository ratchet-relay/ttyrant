import AppKit

// Draws the icon of a plugin that comes with the app: TTYrant's own with the platform's
// mark in a corner, so that nobody takes the plugin for one the platform made. From the
// root of the repository, with the mark, the file and a color for the mark if it has none:
//   swift Tools/draw-plugin-logo.swift Sources/TTYrantUI/Resources/Icons/github_20_solid.svg Plugins/github-issues/logo.png
//   swift Tools/draw-plugin-logo.swift Plugins/jira/mark.svg Plugins/jira/logo.png 1868db
let arguments = CommandLine.arguments
let size = 256.0
let resources = "Sources/TTYrantUI/Resources"
let app = NSImage(contentsOfFile: "\(resources)/AppIcon.png")!
let mark = NSImage(contentsOfFile: arguments[1])!

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current!.imageInterpolation = .high

// The icon without the margin and shadow around it.
let body = 50.0 / 512 * app.size.width
app.draw(
    in: NSRect(x: 0, y: 0, width: size, height: size),
    from: NSRect(x: body, y: body, width: app.size.width - 2 * body, height: app.size.height - 2 * body),
    operation: .sourceOver, fraction: 1)

let badge = NSRect(x: size * 0.5, y: 0, width: size * 0.5, height: size * 0.5)
NSColor.white.setFill()
NSBezierPath(ovalIn: badge).fill()
let place = badge.insetBy(dx: size * 0.045, dy: size * 0.045)
if arguments.count > 3 {
    let hex = Int(arguments[3], radix: 16)!
    let tinted = NSImage(size: place.size, flipped: false) { all in
        mark.draw(in: all.insetBy(dx: size * 0.04, dy: size * 0.04))
        NSColor(
            srgbRed: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255, alpha: 1
        ).set()
        all.fill(using: .sourceAtop)
        return true
    }
    tinted.draw(in: place)
} else {
    mark.draw(in: place)
}

NSGraphicsContext.current!.flushGraphics()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: arguments[2]))
