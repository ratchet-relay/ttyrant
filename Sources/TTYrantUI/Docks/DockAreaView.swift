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
/// the center, which takes the rest. The right and bottom docks are not
/// drawn yet.
@MainActor
final class DockAreaView: NSView {
    static let stripWidth: CGFloat = 36
    static let minimumDockWidth: CGFloat = 140
    static let minimumCenterWidth: CGFloat = 200
    static let lineColor = NSColor(srgbRed: 0.075, green: 0.078, blue: 0.086, alpha: 1)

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

    init(frame: NSRect, panels: [DockPanel]) {
        self.panels = panels
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = TabBarView.barColor.cgColor
        holder.clipsToBounds = true
        addSubview(center)
        addSubview(strip)
        addSubview(holder)
        addSubview(divider)

        for panel in panels {
            let button = DockStripButton(symbol: panel.symbol, title: panel.title)
            button.onClick = { [weak self] in self?.onToggle?(panel.id) }
            button.frame = NSRect(x: 4, y: 0, width: Self.stripWidth - 8, height: Self.stripWidth - 8)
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
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// The dock's width on screen: what the model asks for, as far as the
    /// window has room for it.
    var dockWidth: CGFloat { holder.isHidden ? 0 : clamped(CGFloat(dock.length)) }

    private func clamped(_ width: CGFloat) -> CGFloat {
        let room = bounds.width - Self.stripWidth - Self.minimumCenterWidth - 1
        return max(Self.minimumDockWidth, min(width, room)).rounded()
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        strip.frame = NSRect(x: 0, y: 0, width: Self.stripWidth, height: height)
        var y = height - 6
        for panel in panels {
            guard let button = buttons[panel.id] else { continue }
            y -= button.frame.height
            button.setFrameOrigin(NSPoint(x: 4, y: y))
            y -= 4
        }

        var x = Self.stripWidth
        if !holder.isHidden {
            let width = dockWidth
            holder.frame = NSRect(x: x, y: 0, width: width, height: height)
            x += width
            // The line is the divider's last point; the rest of it lies over
            // the dock's edge, to give the pointer something to hold.
            divider.frame = NSRect(x: x - 4, y: 0, width: 5, height: height)
            x += 1
        }
        center.frame = NSRect(x: x, y: 0, width: max(0, bounds.width - x), height: height)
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
    private let icon = NSImageView()

    init(symbol: String, title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        addSubview(icon)
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func refresh() {
        layer?.backgroundColor = (isOn ? TabBarView.tabColor : isHovered ? TabBarView.hoverColor : .clear).cgColor
        icon.contentTintColor = NSColor(calibratedWhite: isOn ? 0.92 : 0.62, alpha: 1)
    }

    override func layout() {
        super.layout()
        icon.frame = bounds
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

/// The dock's inner edge: a line to look at and a few points to drag.
@MainActor
private final class DockDividerView: NSView {
    /// Called during a drag with the pointer's x in the superview.
    var onDrag: ((CGFloat) -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        DockAreaView.lineColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        onDrag?(superview.convert(event.locationInWindow, from: nil).x)
    }
}
