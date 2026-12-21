import AppKit

/// The Git panel's icon, drawn here: two lines with a commit at each end,
/// the right one curving over to the left with an arrow, as a merge reads.
/// A template image, so the dock tints it like its symbols.
enum GitIcon {
    static let name = "ttyrant.git"

    static func image(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let unit = rect.width / 18
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x * unit, y: y * unit) }
            NSColor.black.setStroke()
            let radius = 1.9 * unit
            let width = 1.3 * unit

            // The commits: two on the left line, one at the foot of the right.
            for center in [point(5, 14), point(5, 4), point(13, 4)] {
                let circle = NSBezierPath(
                    ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                circle.lineWidth = width
                circle.stroke()
            }
            // The left line, between its commits.
            let left = NSBezierPath()
            left.move(to: NSPoint(x: 5 * unit, y: 4 * unit + radius))
            left.line(to: NSPoint(x: 5 * unit, y: 14 * unit - radius))
            left.lineWidth = width
            left.stroke()
            // The right line, up and over to the left.
            let right = NSBezierPath()
            right.move(to: NSPoint(x: 13 * unit, y: 4 * unit + radius))
            right.line(to: point(13, 10.5))
            right.curve(to: point(10.6, 14), controlPoint1: point(13, 12.9), controlPoint2: point(12.1, 14))
            right.line(to: point(9.6, 14))
            right.lineWidth = width
            right.lineCapStyle = .round
            right.lineJoinStyle = .round
            right.stroke()
            // Its arrowhead, pointing left.
            let head = NSBezierPath()
            head.move(to: point(11.5, 16))
            head.line(to: point(9.5, 14))
            head.line(to: point(11.5, 12))
            head.lineWidth = width
            head.lineCapStyle = .round
            head.lineJoinStyle = .round
            head.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Git"
        return image
    }
}
