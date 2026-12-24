import AppKit

// Draws the icon of the GitHub Issues plugin: TTYrant's own with GitHub's mark in a
// corner, so that nobody takes the plugin for one GitHub made. From the root of the
// repository: swift Tools/draw-github-issues-logo.swift Plugins/github-issues/logo.png
let size = 256.0
let resources = "Sources/TTYrantUI/Resources"
let app = NSImage(contentsOfFile: "\(resources)/AppIcon.png")!
let mark = NSImage(contentsOfFile: "\(resources)/Icons/github_20_solid.svg")!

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
mark.draw(in: badge.insetBy(dx: size * 0.045, dy: size * 0.045))

NSGraphicsContext.current!.flushGraphics()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
