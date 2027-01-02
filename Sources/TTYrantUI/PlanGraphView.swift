import AppKit
import DatabaseDriver
import TTYrantKit

/// How much of a plan's cost a step has to have to stand out.
enum PlanHeat {
    case none, warm, hot

    init(_ share: Double?) {
        self = switch share ?? 0 {
        case 0.4...: .hot
        case 0.15...: .warm
        default: .none
        }
    }

    @MainActor var color: NSColor? {
        switch self {
        case .none: nil
        case .warm: .part(.warning, on: .center)
        case .hot: .part(.failure, on: .center)
        }
    }
}

/// Draws a plan's graph. A click picks a step, a double click or Space folds
/// what is inside it, and the arrow keys go from one to the next.
@MainActor
final class PlanGraphView: NSView {
    private(set) var graph = PlanGraph()
    private(set) var selected: Int?
    /// Called with the step picked, and whether a second click may follow,
    /// which has to find the step where the first did.
    var onSelect: ((_ id: Int?, _ mayClickAgain: Bool) -> Void)?
    /// The user dragged the graph, or folded a part of it: it is to stay as it is now.
    var onArrange: (() -> Void)?
    private var font = NSFont.systemFont(ofSize: 12)
    private var textColor = NSColor.textColor
    private var background = NSColor.textBackgroundColor
    /// Where a drag of the background began, in the window.
    private var dragStart: (pointer: NSPoint, origin: NSPoint)?

    /// Under each step, to lift it off the background.
    private let boxShadow = NSShadow()

    private static let inset: CGFloat = 13
    private static let foldSize = NSSize(width: 26, height: 16)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        self.font = font
        textColor = text
        self.background = background
        let isLight = background.hex.flatMap(RGB.init(hex:))?.isLight ?? false
        boxShadow.shadowColor = .black.withAlphaComponent(isLight ? 0.4 : 0.75)
        boxShadow.shadowOffset = .zero
        boxShadow.shadowBlurRadius = 9
        let line = GridCell.lineHeight(for: font)
        graph.metrics.node = NSSize(width: max(206, (font.pointSize * 16).rounded()), height: line * 3 + Self.inset * 2 + 8)
        changed()
    }

    func show(_ graph: PlanGraph) {
        let metrics = self.graph.metrics
        self.graph = graph
        self.graph.metrics = metrics
        selected = nil
        changed()
    }

    /// Nothing moves: the tags are on steps that are there.
    func add(_ advice: [Int: PlanAdvice]) {
        graph.add(advice)
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    private func changed() {
        setFrameSize(graph.size)
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    func select(_ id: Int?, mayClickAgain: Bool = false) {
        if let id, graph.frames[id] == nil {
            graph.reveal(id)
            changed()
        }
        guard id != selected else { return }
        selected = id
        needsDisplay = true
        onSelect?(id, mayClickAgain)
    }

    func toggle(_ id: Int) {
        guard !graph.nodes[id].children.isEmpty else { return }
        onArrange?()
        // It stays where it is on screen: the columns count from the left.
        // Read first, as a graph that gets smaller moves by itself.
        let before = graph.frames[id], origin = enclosingScrollView?.contentView.bounds.origin
        graph.toggle(id)
        if let selected { select(graph.shown(selected)) }
        changed()
        guard let before, let origin, let after = graph.frames[id] else { return }
        scroll(NSPoint(x: origin.x + after.minX - before.minX, y: origin.y + after.minY - before.minY))
    }

    func scrollToNode(_ id: Int) {
        guard let frame = graph.frames[id] else { return }
        scrollToVisible(frame.insetBy(dx: -graph.metrics.margin, dy: -graph.metrics.margin))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        for (id, frame) in graph.frames {
            guard let parent = graph.nodes[id].parent, let to = graph.frames[parent] else { continue }
            drawLine(from: id, frame, to: to, in: dirtyRect)
        }
        for (id, frame) in graph.frames where frame.insetBy(dx: -24, dy: -12).intersects(dirtyRect) { draw(id, in: frame) }
    }

    private func drawLine(from id: Int, _ frame: NSRect, to: NSRect, in dirtyRect: NSRect) {
        let start = NSPoint(x: frame.maxX, y: frame.midY), end = NSPoint(x: to.minX, y: to.midY)
        let box = NSRect(x: start.x, y: min(start.y, end.y), width: end.x - start.x, height: abs(end.y - start.y))
        guard box.insetBy(dx: -8, dy: -8).intersects(dirtyRect) else { return }
        let path = NSBezierPath()
        path.move(to: start)
        let middle = (start.x + end.x) / 2
        path.curve(to: end, controlPoint1: NSPoint(x: middle, y: start.y), controlPoint2: NSPoint(x: middle, y: end.y))
        path.lineWidth = graph.lineWidth(from: id)
        // Solid, so that lines that meet do not darken each other.
        (background.blended(withFraction: 0.42, of: textColor) ?? textColor).setStroke()
        path.stroke()
    }

    private func draw(_ id: Int, in frame: NSRect) {
        let node = graph.nodes[id], share = graph.shownShare(id), heat = PlanHeat(share).color
        let box = NSBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
        box.lineWidth = id == selected ? 3 : 2
        background.withAlphaComponent(1).setFill()
        NSGraphicsContext.saveGraphicsState()
        boxShadow.set()
        // Cast by the lower part of the box, so that it shows below and hardly above.
        // A shadow's offset goes up or down by how what is drawn on is flipped.
        NSBezierPath(roundedRect: NSRect(x: frame.minX + 3, y: frame.minY + 8, width: frame.width - 6, height: frame.height - 8), xRadius: 7, yRadius: 7).fill()
        NSGraphicsContext.restoreGraphicsState()
        box.fill()
        (heat?.withAlphaComponent(0.13) ?? textColor.withAlphaComponent(0.12)).setFill()
        box.fill()
        if id == selected {
            NSColor.part(.accent, on: .center).setStroke()
        } else {
            (heat?.withAlphaComponent(0.8) ?? textColor.withAlphaComponent(0.38)).setStroke()
        }
        box.stroke()

        let line = GridCell.lineHeight(for: font)
        let inner = frame.insetBy(dx: Self.inset, dy: Self.inset)
        let bold = GridHeaderCell.font(for: font)
        let percent = PlanText.share(share)
        let percentWidth = percent.isEmpty ? 0 : (percent as NSString).size(withAttributes: [.font: bold]).width.rounded(.up) + 1
        draw(node.step.name, bold, textColor, NSRect(x: inner.minX, y: inner.minY, width: inner.width - percentWidth - 6, height: line))
        draw(percent, bold, heat ?? textColor,
             NSRect(x: inner.maxX - percentWidth, y: inner.minY, width: percentWidth, height: line))
        let lines = [PlanText.place(of: node.step), PlanText.flow(node.step)].filter { !$0.isEmpty }
        for (index, text) in lines.enumerated() {
            draw(text, font, textColor.withAlphaComponent(index == 0 && lines.count == 2 ? 1 : 0.88),
                 NSRect(x: inner.minX, y: inner.minY + line * CGFloat(index + 1), width: inner.width, height: line))
        }
        if let share {
            let track = NSRect(x: inner.minX, y: inner.maxY - 4, width: inner.width, height: 4)
            fill(track, textColor.withAlphaComponent(0.18))
            var bar = track
            bar.size.width = share > 0 ? max((track.width * share).rounded(), 2) : 0
            fill(bar, heat ?? textColor.withAlphaComponent(0.8))
        }
        if let mark = adviceFrame(id) { drawAdviceMark(in: mark) }
        if let fold = foldFrame(id) { drawFold(id, in: fold) }
    }

    private func fill(_ rect: NSRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
    }

    private func draw(_ text: String, _ font: NSFont, _ color: NSColor, _ rect: NSRect) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
            .draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private static let adviceMark = "Advice" as NSString
    private static let adviceFont = NSFont.systemFont(ofSize: 10, weight: .semibold)

    /// On the top edge of a step that there is advice on, and partly above it.
    func adviceFrame(_ id: Int) -> NSRect? {
        guard let frame = graph.frames[id], graph.nodes[id].advice != nil else { return nil }
        let width = Self.adviceMark.size(withAttributes: [.font: Self.adviceFont]).width + 14
        return NSRect(x: frame.maxX - width - 12, y: frame.minY - 7, width: width, height: 16)
    }

    private func drawAdviceMark(in rect: NSRect) {
        let color = NSColor.part(.accent, on: .center)
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.adviceFont, .foregroundColor: color]
        let size = Self.adviceMark.size(withAttributes: attributes)
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
        background.withAlphaComponent(1).setFill()
        shape.fill()
        color.setStroke()
        shape.stroke()
        Self.adviceMark.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    /// On the edge that the rows come in by: folds what is inside a step, and
    /// says how many steps are folded.
    func foldFrame(_ id: Int) -> NSRect? {
        guard let frame = graph.frames[id], !graph.nodes[id].children.isEmpty else { return nil }
        let isFolded = graph.folded.contains(id)
        let width = isFolded ? Self.foldSize.width + CGFloat(max(String(graph.nodes[id].stepsInside).count - 1, 0)) * 7 : Self.foldSize.height
        return NSRect(x: frame.minX + Self.foldSize.height / 2 - width, y: frame.midY - Self.foldSize.height / 2, width: width, height: Self.foldSize.height)
    }

    private func drawFold(_ id: Int, in rect: NSRect) {
        let isFolded = graph.folded.contains(id)
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
        background.withAlphaComponent(1).setFill()
        shape.fill()
        textColor.withAlphaComponent(0.6).setStroke()
        shape.stroke()
        let text = (isFolded ? "+\(graph.nodes[id].stepsInside)" : "−") as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold), .foregroundColor: textColor,
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    // MARK: Mouse and keys

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if let id = graph.frames.keys.first(where: { foldFrame($0)?.insetBy(dx: -3, dy: -3).contains(point) == true }) { return toggle(id) }
        guard let id = graph.node(at: point) ?? graph.frames.keys.first(where: { adviceFrame($0)?.contains(point) == true }) else {
            dragStart = enclosingScrollView.map { (event.locationInWindow, $0.contentView.bounds.origin) }
            return
        }
        // Also one with nothing to fold: the second click is not to land on another.
        if event.clickCount == 2 { toggle(id) } else { select(id, mayClickAgain: true) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let scroll = enclosingScrollView else { return }
        onArrange?()
        let scale = scroll.magnification
        self.scroll(NSPoint(
            x: dragStart.origin.x - (event.locationInWindow.x - dragStart.pointer.x) / scale,
            y: dragStart.origin.y + (event.locationInWindow.y - dragStart.pointer.y) / scale))
    }

    /// A click beside the steps, and not a drag, picks none.
    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        guard let start = dragStart?.pointer else { return }
        if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) < 3 { select(nil) }
    }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if plain, event.charactersIgnoringModifiers == " ", let selected { return toggle(selected) }
        if plain, event.keyCode == 53, selected != nil { return select(nil) }
        let direction: PlanGraph.Direction? =
            switch event.specialKey {
            case .leftArrow: .left
            case .rightArrow: .right
            case .upArrow: .up
            case .downArrow: .down
            default: nil
            }
        guard plain, let direction else { return super.keyDown(with: event) }
        move(direction)
    }

    func move(_ direction: PlanGraph.Direction) {
        // The first key picks the step that gives the result.
        guard let next = selected.map({ graph.neighbor(of: $0, direction) }) ?? graph.nodes.first?.id else { return }
        select(next)
        scrollToNode(next)
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Plan" }

    override func accessibilityChildren() -> [Any]? {
        graph.frames.keys.sorted().map { id in
            let element = PlanGraphElement(press: { [weak self] in self?.select(id) }, frame: { [weak self] in self?.screenFrame(id) ?? .zero })
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(PlanText.spoken(
                graph.nodes[id].step, share: graph.shownShare(id), hasAdvice: graph.nodes[id].advice != nil))
            element.setAccessibilitySelected(id == selected)
            return element
        }
    }

    /// Where a step is on the screen, at the zoom it is drawn at.
    private func screenFrame(_ id: Int) -> NSRect {
        guard let window, let frame = graph.frames[id] else { return .zero }
        return window.convertToScreen(convert(frame, to: nil))
    }
}

/// A step of the graph, for VoiceOver.
private final class PlanGraphElement: NSAccessibilityElement {
    private let press: @MainActor @Sendable () -> Void
    private let frame: @MainActor @Sendable () -> NSRect

    init(press: @escaping @MainActor @Sendable () -> Void, frame: @escaping @MainActor @Sendable () -> NSRect) {
        self.press = press
        self.frame = frame
        super.init()
    }

    /// Asked for each time, as the graph can be scrolled and zoomed.
    override func accessibilityFrame() -> NSRect {
        let frame = frame
        return MainActor.assumeIsolated { frame() }
    }

    override func accessibilityPerformPress() -> Bool {
        let press = press
        MainActor.assumeIsolated { press() }
        return true
    }
}

/// Keeps what is smaller than it in the middle.
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let document = documentView?.frame else { return rect }
        if document.width < rect.width { rect.origin.x = ((document.width - rect.width) / 2).rounded() }
        if document.height < rect.height { rect.origin.y = ((document.height - rect.height) / 2).rounded() }
        return rect
    }
}
