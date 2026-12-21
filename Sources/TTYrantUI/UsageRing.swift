import AppKit
import TTYrantKit

/// A line around the terminals' island that runs clockwise from its top left
/// corner as the selected pane's agent fills its context, all the way around
/// at the `/clear` mark, in the usage colors.
@MainActor
final class UsageRing {
    let layer = CAShapeLayer()

    /// How far the agent's context has come toward the mark, 0 to 1; nil
    /// draws nothing.
    var usage: Double? {
        didSet {
            guard usage != oldValue else { return }
            layer.isHidden = usage == nil
            paint()
        }
    }

    var colors = Appearance.defaultAgentUsageColors {
        didSet { if colors != oldValue { paint() } }
    }

    /// How thick the line is, in points.
    var width = Appearance.defaultAgentUsageBorderWidth {
        didSet {
            guard width != oldValue else { return }
            layer.lineWidth = width
            if let fitted { fit(fitted.bounds, radius: fitted.radius) }
        }
    }

    /// Where the line was last fitted, to fit it again at another width.
    private var fitted: (bounds: CGRect, radius: CGFloat)?

    init() {
        layer.fillColor = nil
        layer.lineWidth = width
        layer.lineCap = .round
        layer.strokeEnd = 0
        layer.isHidden = true
        // Over the panes inside the island.
        layer.zPosition = 10
        // It grows and changes color by animation; only the shape snaps.
        layer.actions = ["path": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }

    /// Fits the line inside `bounds`, rounded as the island is.
    func fit(_ bounds: CGRect, radius: CGFloat) {
        fitted = (bounds, radius)
        // A stroke straddles its path: all of it stays inside the island.
        let inset = max(1, width / 2 + 0.5)
        layer.frame = bounds
        layer.path = Self.clockwiseFromTopLeft(bounds.insetBy(dx: inset, dy: inset), radius: max(0, radius - inset))
    }

    private func paint() {
        guard let usage else { return }
        layer.strokeEnd = min(1, max(0, usage))
        layer.strokeColor = UsageColor.at(usage, in: colors).cgColor
    }

    /// A rounded rectangle traced from its top left corner, clockwise as it
    /// is seen, so that a stroke cut short grows the way a clock's hand goes.
    private static func clockwiseFromTopLeft(_ rect: CGRect, radius: CGFloat) -> CGPath? {
        guard rect.width > radius * 2, rect.height > radius * 2 else { return nil }
        // The view's y goes up: its top is `maxY`.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: radius)
        path.closeSubpath()
        return path
    }
}
