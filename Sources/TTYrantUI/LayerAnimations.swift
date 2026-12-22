import AppKit
import SwiftUI

/// A view whose layers Core Animation moves. SwiftUI's own way, a
/// `TimelineView(.animation)`, sends everything around it through update and
/// layout at every frame: one pulsing dot kept a core busy.
class LayerAnimationView: NSView {
    /// The frames a second these small movements need.
    private static let frames: Float = 30

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Starts the animations. Called each time the view comes to a window,
    /// as its layers lose them when it leaves one.
    func animate() {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { animate() }
    }

    /// A click is for the row it is in.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Repeats `values`, spread evenly over `period` seconds, for as long as
    /// the layer shows. In step with every other one of the same period.
    func loop(
        _ key: String, on layer: CALayer, period: TimeInterval, values: [Any], mode: CAAnimationCalculationMode = .linear
    ) {
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.values = values
        animation.calculationMode = mode
        animation.duration = period
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.timeOffset = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        animation.preferredFrameRateRange = CAFrameRateRange(
            minimum: Self.frames / 2, maximum: Self.frames, preferred: Self.frames)
        layer.add(animation, forKey: key)
    }
}

/// A dot or an icon that fades in and out: from full to a third and back.
/// It fills the space it is given, an icon at its own size in the middle.
struct PulsingMark: NSViewRepresentable {
    enum Shape: Equatable {
        case dot
        case icon(Icon)
    }

    let shape: Shape
    let color: NSColor

    func makeNSView(context: Context) -> PulsingMarkView { PulsingMarkView(shape) }

    func updateNSView(_ view: PulsingMarkView, context: Context) {
        if view.shape != shape { view.shape = shape }
        if view.color != color { view.color = color }
    }
}

final class PulsingMarkView: LayerAnimationView {
    var shape: PulsingMark.Shape { didSet { showShape() } }
    var color: NSColor? {
        get { mark.contentTintColor }
        set { mark.contentTintColor = newValue }
    }
    private let mark = NSImageView()

    init(_ shape: PulsingMark.Shape) {
        self.shape = shape
        super.init(frame: .zero)
        mark.autoresizingMask = [.width, .height]
        addSubview(mark)
        showShape()
    }

    private func showShape() {
        switch shape {
        case .dot:
            mark.image = Self.dot
            mark.imageScaling = .scaleProportionallyUpOrDown
        case .icon(let icon):
            mark.image = icon.image(size: 16)
            mark.imageScaling = .scaleNone
        }
    }

    private static let dot: NSImage = {
        let image = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { bounds in
            NSBezierPath(ovalIn: bounds).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    override func animate() {
        guard let layer else { return }
        loop(
            "opacity", on: layer, period: Pulse.period,
            values: (0...24).map { Pulse.opacity(at: Double($0) / 24 * Pulse.period) })
    }
}

enum Pulse {
    static let period: TimeInterval = 1.2

    /// From full to a third and back, once a period.
    static func opacity(at time: TimeInterval) -> Double { 2.0 / 3 + cos(time / period * 2 * .pi) / 3 }
}

/// Claude's figure, dancing.
struct DancingFigure: NSViewRepresentable {
    let color: NSColor

    func makeNSView(context: Context) -> DancingFigureView { DancingFigureView(color) }
    func updateNSView(_ view: DancingFigureView, context: Context) {}
}

final class DancingFigureView: LayerAnimationView {
    /// The sway takes two seconds; the hops and the steps fit into it.
    private static let period: TimeInterval = 2
    private let figure = CAShapeLayer()

    init(_ color: NSColor) {
        super.init(frame: .zero)
        figure.fillColor = color.cgColor
        // It hops and sways about its feet.
        figure.anchorPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(figure)
    }

    override func layout() {
        super.layout()
        guard figure.bounds.size != bounds.size else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        figure.bounds = CGRect(origin: .zero, size: bounds.size)
        figure.position = CGPoint(x: bounds.midX, y: bounds.minY)
        figure.path = path(feetIn: false)
        CATransaction.commit()
        animate()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        figure.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func animate() {
        guard window != nil, !bounds.isEmpty else { return }
        loop(
            "transform", on: figure, period: Self.period,
            values: (0...80).map { NSValue(caTransform3D: Self.pose(at: Double($0) / 80 * Self.period)) })
        loop("path", on: figure, period: 1, values: [path(feetIn: false), path(feetIn: true)], mode: .discrete)
    }

    /// The figure, turned over: a layer's y runs up, a shape's down.
    private func path(feetIn: Bool) -> CGPath {
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
        return ClaudeFigure(feetIn: feetIn).path(in: CGRect(origin: .zero, size: bounds.size)).applying(flip).cgPath
    }

    /// Two hops a second, squashed where it lands, and a sway every two.
    private static func pose(at time: TimeInterval) -> CATransform3D {
        let hop = abs(sin(time * 2 * .pi))
        let sway = CATransform3DMakeRotation(-sin(time * .pi) * 0.22, 0, 0, 1)
        let squash = CATransform3DMakeScale(1 + 0.08 * (1 - hop), 1 - 0.1 * (1 - hop), 1)
        return CATransform3DConcat(
            CATransform3DConcat(sway, squash), CATransform3DMakeTranslation(0, 2.5 * hop - 1, 0))
    }
}
