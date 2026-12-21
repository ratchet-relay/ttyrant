import AppKit
import TTYrantKit

/// One panel a dock can show. Panels are hardcoded for now; the declarative
/// layer will make these from data later.
@MainActor
struct DockPanel {
    let id: String
    let title: String
    /// An SF Symbol name, for the panel's button in the strip.
    let symbol: String
    let view: NSView
}

/// Everything between the tab bar and the status bar: the strip of panel
/// buttons on the left edge, the left dock beside it when it is open, and
/// the center, which takes the rest. The dock and the center are islands:
/// rounded boxes in the terminal's color, apart from each other on the
/// window's frame, as in IntelliJ. The right and bottom docks are not drawn
/// yet.
@MainActor
final class DockAreaView: NSView {
    static let stripWidth: CGFloat = 40
    /// The frame left showing between two islands and at the window's edges.
    static let gap: CGFloat = 5
    static let islandRadius: CGFloat = 10
    static let minimumDockWidth: CGFloat = 140
    static let minimumCenterWidth: CGFloat = 200

    /// What the islands are filled with: the terminal's background.
    var islandColor = NSColor.black {
        didSet { paint() }
    }

    /// True when the terminals' background lets through what is behind the
    /// window. The center island is then left empty for the panes to paint,
    /// and the frame is drawn around it and not under it. The docks' own
    /// islands stay solid.
    var isTranslucent = false {
        didSet { if isTranslucent != oldValue { paint() } }
    }

    /// Whether what shows through the center is blurred.
    var blursBehind = false {
        didSet { if blursBehind != oldValue { paint() } }
    }

    /// The frame around the islands, with a hole where the center is while
    /// that is see-through.
    private let frameLayer = CAShapeLayer()
    private let blur = NSVisualEffectView()

    /// Repaints the frame in the window's colors, which follow the theme.
    func paintChrome() {
        frameLayer.fillColor = ChromeColors.shared.tab.cgColor
        buttons.values.forEach { $0.refresh() }
    }

    private func paint() {
        holder.layer?.backgroundColor = islandColor.cgColor
        rightHolder.layer?.backgroundColor = islandColor.cgColor
        center.layer?.backgroundColor = isTranslucent ? NSColor.clear.cgColor : islandColor.cgColor
        blur.isHidden = !(isTranslucent && blursBehind)
        paintFrame()
    }

    private func paintFrame() {
        let path = CGMutablePath()
        path.addRect(bounds)
        if isTranslucent, center.frame.width > 1, center.frame.height > 1 {
            // A hair inside the island's edge, so that nothing shows
            // between the two at the corners.
            let hole = center.frame.insetBy(dx: 0.5, dy: 0.5)
            let radius = min(Self.islandRadius, hole.width / 2, hole.height / 2)
            path.addRoundedRect(in: hole, cornerWidth: radius, cornerHeight: radius)
        }
        frameLayer.frame = bounds
        frameLayer.path = path
        blur.frame = center.frame
    }

    /// Where the selected tab's panes go.
    let center = NSView()
    /// Called with a panel's id when its button in the strip is clicked.
    var onToggle: ((String) -> Void)?
    /// Called with the width the user dragged the dock to.
    var onResize: ((Double) -> Void)?

    private let panels: [DockPanel]
    private let strip = NSView()
    private let holder = NSView()
    private let divider = DockDividerView()
    private var buttons: [String: DockStripButton] = [:]
    private var dock = Dock()

    /// Called with the width the user dragged the right dock to.
    var onResizeRight: ((Double) -> Void)?
    /// The right dock's panels, by id. It has no strip: an action shows one.
    private let rightPanels: [String: NSView]
    private let rightHolder = NSView()
    private let rightDivider = DockDividerView()
    private var rightDock = Dock()

    init(frame: NSRect, panels: [DockPanel], rightPanels: [String: NSView]) {
        self.panels = panels
        self.rightPanels = rightPanels
        super.init(frame: frame)
        wantsLayer = true
        // The frame around the islands is the selected tab's color: the tab,
        // the strip under the bar and the window's borders are one piece.
        frameLayer.fillRule = .evenOdd
        paintChrome()
        frameLayer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(frameLayer)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = Self.islandRadius
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        blur.isHidden = true
        addSubview(blur)
        for island in [holder, center, rightHolder] {
            island.wantsLayer = true
            island.layer?.cornerRadius = Self.islandRadius
            island.layer?.cornerCurve = .continuous
            island.layer?.masksToBounds = true
        }
        addSubview(center)
        addSubview(strip)
        addSubview(holder)
        addSubview(divider)
        addSubview(rightHolder)
        addSubview(rightDivider)
        for panel in rightPanels.values {
            panel.frame = rightHolder.bounds
            panel.autoresizingMask = [.width, .height]
            panel.isHidden = true
            rightHolder.addSubview(panel)
        }
        rightHolder.isHidden = true
        rightDivider.isHidden = true
        rightDivider.onDrag = { [weak self] x in
            guard let self else { return }
            // `x` is where the gap's left edge should be; the dock is what
            // lies right of the gap, up to the gap at the window's edge.
            onResizeRight?(Double(clampedRight(bounds.width - x - 2 * Self.gap)))
        }

        for panel in panels {
            let button = DockStripButton(symbol: panel.symbol, title: panel.title)
            button.onClick = { [weak self] in self?.onToggle?(panel.id) }
            button.frame = NSRect(x: 0, y: 0, width: 30, height: 30)
            buttons[panel.id] = button
            strip.addSubview(button)
        }
        divider.onDrag = { [weak self] x in
            guard let self else { return }
            onResize?(Double(clamped(x - Self.stripWidth)))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Puts a count on a panel's button in the strip, in `color`; zero
    /// takes it off.
    func setBadge(_ count: Int, color: NSColor = TabBarView.attentionColor, panel: String) {
        buttons[panel]?.badge = count
        buttons[panel]?.badgeColor = color
    }

    /// Draws the left dock as the model has it.
    func show(_ dock: Dock) {
        self.dock = dock
        let shown = dock.isVisible ? panels.first { $0.id == dock.selectedPanel } : nil
        for panel in panels {
            buttons[panel.id]?.isOn = panel.id == shown?.id
            if panel.id != shown?.id { panel.view.removeFromSuperview() }
        }
        if let shown, shown.view.superview !== holder {
            shown.view.frame = holder.bounds
            shown.view.autoresizingMask = [.width, .height]
            holder.addSubview(shown.view)
        }
        holder.isHidden = shown == nil
        divider.isHidden = shown == nil
        arrange()
    }

    /// Draws the right dock as the model has it.
    func showRight(_ dock: Dock) {
        rightDock = dock
        for (id, panel) in rightPanels { panel.isHidden = id != dock.selectedPanel }
        rightHolder.isHidden = !dock.isVisible
        rightDivider.isHidden = !dock.isVisible
        arrange()
    }

    private var rightWidth: CGFloat { rightHolder.isHidden ? 0 : clampedRight(CGFloat(rightDock.length)) }

    private func clampedRight(_ width: CGFloat) -> CGFloat {
        let left = holder.isHidden ? 0 : dockWidth + Self.gap
        let room = bounds.width - Self.stripWidth - left - Self.minimumCenterWidth - 3 * Self.gap
        return max(Self.minimumDockWidth, min(width, room)).rounded()
    }

    /// The dock's width on screen: what the model asks for, as far as the
    /// window has room for it.
    var dockWidth: CGFloat { holder.isHidden ? 0 : clamped(CGFloat(dock.length)) }

    private func clamped(_ width: CGFloat) -> CGFloat {
        let room = bounds.width - Self.stripWidth - Self.minimumCenterWidth - 2 * Self.gap
        return max(Self.minimumDockWidth, min(width, room)).rounded()
    }

    override func layout() {
        super.layout()
        arrange()
    }

    /// Puts the strip, the dock and the center where the model has them. Done
    /// at once when the dock changes, not left to the next layout pass: the
    /// panes must follow a dragged edge as it moves.
    private func arrange() {
        // The tab bar's strip is frame too, so the islands leave only what
        // makes the frame above them as thick as it is at their sides.
        let height = bounds.height - max(0, Self.gap - TabBarView.stripHeight)
        // Clear of the frame's rounded corner above the first button.
        var y = height - 4
        strip.frame = NSRect(x: 0, y: 0, width: Self.stripWidth, height: height)
        for panel in panels {
            guard let button = buttons[panel.id] else { continue }
            y -= button.frame.height
            button.setFrameOrigin(NSPoint(x: ((Self.stripWidth - button.frame.width) / 2).rounded(), y: y))
            y -= 6
        }

        var x = Self.stripWidth
        if !holder.isHidden {
            let width = dockWidth
            holder.frame = NSRect(x: x, y: 0, width: width, height: height)
            x += width
            // The frame between the two islands is what the pointer drags.
            divider.frame = NSRect(
                x: x - DockDividerView.overlap, y: 0, width: Self.gap + 2 * DockDividerView.overlap, height: height)
            x += Self.gap
        }
        var right = bounds.width - Self.gap
        if !rightHolder.isHidden {
            let width = rightWidth
            right -= width
            rightHolder.frame = NSRect(x: right, y: 0, width: width, height: height)
            right -= Self.gap
            rightDivider.frame = NSRect(
                x: right - DockDividerView.overlap, y: 0, width: Self.gap + 2 * DockDividerView.overlap, height: height)
        }
        center.frame = NSRect(x: x, y: 0, width: max(0, right - x), height: height)
        paintFrame()
    }
}

/// A panel's button in the strip: lit while its panel is on show.
@MainActor
private final class DockStripButton: NSView {
    var onClick: (() -> Void)?
    var isOn = false {
        didSet { if isOn != oldValue { refresh() } }
    }
    private var isHovered = false {
        didSet { if isHovered != oldValue { refresh() } }
    }
    /// A count shown at the button's top right corner; none at zero.
    var badge = 0 {
        didSet {
            guard badge != oldValue else { return }
            badgeLabel.stringValue = badge > 9 ? "9+" : "\(badge)"
            badgeLabel.isHidden = badge == 0
            needsLayout = true
        }
    }
    /// The color behind the count.
    var badgeColor = TabBarView.attentionColor {
        didSet { badgeLabel.layer?.backgroundColor = badgeColor.cgColor }
    }
    private let icon = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "")

    init(symbol: String, title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        icon.image =
            symbol == GitIcon.name
            ? GitIcon.image() : NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        addSubview(icon)
        badgeLabel.font = .systemFont(ofSize: 9, weight: .bold)
        badgeLabel.textColor = .black
        badgeLabel.alignment = .center
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.backgroundColor = badgeColor.cgColor
        badgeLabel.layer?.cornerRadius = 7
        badgeLabel.isHidden = true
        addSubview(badgeLabel)
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func refresh() {
        // Lit in the accent color while its panel is open, as IntelliJ does.
        let hover = NSColor.ink(1, alpha: 0.09)
        layer?.backgroundColor = (isOn ? NSColor.controlAccentColor : isHovered ? hover : .clear).cgColor
        icon.contentTintColor = isOn ? .white : NSColor.ink(0.72, alpha: 1)
    }

    override func layout() {
        super.layout()
        icon.frame = bounds
        let width = max(14, badgeLabel.intrinsicContentSize.width + 6)
        // Inside the button: what reaches past its bounds is not drawn.
        badgeLabel.frame = NSRect(x: bounds.maxX - width, y: bounds.maxY - 14, width: width, height: 14)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

/// The gap between the dock and the center, which the pointer drags to
/// resize the dock. It reaches a little way over both islands, so it is not
/// a three point target, and shows a line while the pointer is on it.
@MainActor
private final class DockDividerView: NSView {
    /// How far the view reaches over the island on each side of the gap.
    static let overlap: CGFloat = 4

    /// Called during a drag with the x, in the superview, the dock's edge
    /// should move to.
    var onDrag: ((CGFloat) -> Void)?

    /// Where in the view the press landed, so the edge does not jump to the pointer.
    private var grab: CGFloat?
    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered || grab != nil else { return }
        NSColor.controlAccentColor.setFill()
        let line = NSRect(x: bounds.midX - 1, y: DockAreaView.islandRadius, width: 2, height: bounds.height - 2 * DockAreaView.islandRadius)
        NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp], owner: self))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        grab = convert(event.locationInWindow, from: nil).x - Self.overlap
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview, let grab else { return }
        NSCursor.resizeLeftRight.set()
        onDrag?(superview.convert(event.locationInWindow, from: nil).x - grab)
    }

    override func mouseUp(with event: NSEvent) {
        grab = nil
        needsDisplay = true
    }
}
