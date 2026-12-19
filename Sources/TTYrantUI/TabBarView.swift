import AppKit
import TTYrantKit

struct TabBarItem: Equatable {
    let id: TabID
    var title: String
}

@MainActor
protocol TabBarDelegate: AnyObject {
    func tabBar(_ bar: TabBarView, select id: TabID)
    func tabBar(_ bar: TabBarView, close id: TabID)
    func tabBar(_ bar: TabBarView, move id: TabID, to index: Int)
    func tabBarNewTab(_ bar: TabBarView)
    /// The tab was dropped away from every tab bar, at a point on the screen.
    func tabBar(_ bar: TabBarView, tearOff id: TabID, at screenPoint: NSPoint)
    /// The tab was dropped on another window's tab bar.
    func tabBar(_ bar: TabBarView, give id: TabID, to target: TabBarView, at index: Int)
}

/// The window's tab strip. A tab follows the pointer while it is dragged:
/// along the bar to reorder, and as a floating copy once it leaves the bar,
/// to drop on another window's bar or anywhere else for a window of its own.
@MainActor
final class TabBarView: NSView {
    static let height: CGFloat = 42
    /// Room for the window's close, minimize and zoom buttons.
    private static let leadingInset: CGFloat = 78
    private static let maximumTabWidth: CGFloat = 240
    private static let addButtonWidth: CGFloat = 32
    /// Browser colors: a dark frame, and a lighter selected tab that runs
    /// into a strip of its own color along the bottom of the bar.
    static let barColor = NSColor(srgbRed: 0.118, green: 0.122, blue: 0.133, alpha: 1)
    static let tabColor = NSColor(srgbRed: 0.208, green: 0.212, blue: 0.227, alpha: 1)
    static let stripHeight: CGFloat = 3
    /// The gap between the top of the window and the top of a tab.
    static let topGap: CGFloat = 5
    /// How far below the top of the window the middle of a tab is.
    static var tabCenterFromTop: CGFloat { topGap + (height - topGap - stripHeight) / 2 }
    /// How far above or below a bar the pointer still counts as on it.
    private static let slack: CGFloat = 14

    weak var delegate: TabBarDelegate?

    private static let bars = NSHashTable<TabBarView>.weakObjects()

    private var items: [TabBarItem] = []
    private var selected: TabID?
    private var views: [TabID: TabItemView] = [:]
    /// The font of the tab titles.
    var font = NSFont.systemFont(ofSize: 13) {
        didSet { views.values.forEach { $0.font = font } }
    }
    private let addButton: NSButton
    private let dropIndicator = NSView()
    private let strip = NSView()
    private var dropIndex: Int?
    private var drag: Drag?
    private var pendingUpdate: (items: [TabBarItem], selected: TabID?)?

    private struct Drag {
        let id: TabID
        let originalIndex: Int
        /// Where in the tab the pointer took hold.
        let grabOffset: CGFloat
        let start: NSPoint
        var started = false
        var ghost: NSWindow?
        weak var target: TabBarView?
        var isDetached: Bool { ghost != nil }
    }

    override init(frame: NSRect) {
        let image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab") ?? NSImage()
        addButton = NSButton(image: image, target: nil, action: nil)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Self.barColor.cgColor

        // The selected tab flares into this strip, which runs to both edges
        // of the window: the tab is joined to the window, as in Chrome.
        strip.wantsLayer = true
        strip.layer?.backgroundColor = Self.tabColor.cgColor
        addSubview(strip)

        addButton.isBordered = false
        addButton.contentTintColor = NSColor(calibratedWhite: 0.62, alpha: 1)
        addButton.target = self
        addButton.action = #selector(addTab)
        addSubview(addButton)

        dropIndicator.wantsLayer = true
        dropIndicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dropIndicator.isHidden = true
        addSubview(dropIndicator)

        Self.bars.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // The window is not movable by its title bar (see the window controller),
    // so the empty part of the bar starts the move itself.
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }

    @objc private func addTab() { delegate?.tabBarNewTab(self) }

    /// How round the bar's bottom corners are, where the strip turns down
    /// into the window's side borders.
    private static let edgeRadius: CGFloat = 10

    /// The strip does not run square into the window's edges: at each end
    /// it curves down into the frame at the side, the way the selected tab's
    /// feet curve into the strip.
    override func draw(_ dirtyRect: NSRect) {
        let radius = Self.edgeRadius, y = Self.stripHeight, width = bounds.width
        Self.tabColor.setFill()
        let left = NSBezierPath()
        left.move(to: NSPoint(x: 0, y: y))
        left.line(to: NSPoint(x: radius, y: y))
        left.appendArc(
            withCenter: NSPoint(x: radius, y: y + radius), radius: radius, startAngle: 270, endAngle: 180,
            clockwise: true)
        left.close()
        left.fill()
        let right = NSBezierPath()
        right.move(to: NSPoint(x: width, y: y))
        right.line(to: NSPoint(x: width - radius, y: y))
        right.appendArc(
            withCenter: NSPoint(x: width - radius, y: y + radius), radius: radius, startAngle: 270, endAngle: 0,
            clockwise: false)
        right.close()
        right.fill()
    }

    // MARK: Contents

    func update(items: [TabBarItem], selected: TabID?) {
        // A drag owns the order until it ends.
        guard drag == nil else {
            pendingUpdate = (items, selected)
            return
        }
        self.items = items
        self.selected = selected

        let wanted = Set(items.map(\.id))
        for (id, view) in views where !wanted.contains(id) {
            view.removeFromSuperview()
            views[id] = nil
        }
        for item in items {
            let view = views[item.id] ?? makeItemView(item.id)
            view.title = item.title
            view.isSelected = item.id == selected
        }
        updateSeparators()
        layoutTabs(animated: false)
    }

    /// A hairline sits between two tabs when neither is the selected one.
    private func updateSeparators() {
        for (index, item) in items.enumerated() {
            let next = index + 1 < items.count ? items[index + 1].id : nil
            views[item.id]?.showsSeparator = item.id != selected && next != selected && next != nil
        }
    }

    private func makeItemView(_ id: TabID) -> TabItemView {
        let view = TabItemView(id: id, bar: self)
        view.font = font
        views[id] = view
        addSubview(view, positioned: .below, relativeTo: dropIndicator)
        return view
    }

    override func layout() {
        super.layout()
        layoutTabs(animated: false)
    }

    private func tabWidth(count: Int) -> CGFloat {
        let room = bounds.width - Self.leadingInset - Self.addButtonWidth
        return min(Self.maximumTabWidth, max(40, room / CGFloat(max(count, 1))))
    }

    /// Tabs in the bar now: all of them, less one that is floating.
    private var shown: [TabBarItem] {
        guard let drag, drag.isDetached else { return items }
        return items.filter { $0.id != drag.id }
    }

    private func layoutTabs(animated: Bool) {
        let shown = shown
        let width = tabWidth(count: shown.count)
        var x = Self.leadingInset
        for item in shown {
            let frame = NSRect(x: x, y: Self.stripHeight, width: width, height: bounds.height - Self.stripHeight)
            x += width
            guard let view = views[item.id] else { continue }
            // The tab under the pointer is placed by the drag.
            if let drag, drag.id == item.id, drag.started {
                view.setFrameSize(frame.size)
            } else if animated {
                view.animator().frame = frame
            } else {
                view.frame = frame
            }
        }
        strip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.stripHeight)
        // Level with the tab titles.
        addButton.frame = NSRect(
            x: x, y: Self.stripHeight, width: Self.addButtonWidth,
            height: bounds.height - Self.stripHeight - Self.topGap)

        if let dropIndex {
            dropIndicator.frame = NSRect(
                x: Self.leadingInset + CGFloat(dropIndex) * width - 1, y: 8, width: 2, height: bounds.height - 16)
        }
        dropIndicator.isHidden = dropIndex == nil
    }

    // MARK: Dragging

    /// The slot a tab centered at `x` belongs in, among `count` tabs.
    private func slot(forCenter x: CGFloat, count: Int) -> Int {
        let index = Int(((x - Self.leadingInset) / tabWidth(count: count)).rounded(.down))
        return min(max(index, 0), max(count - 1, 0))
    }

    /// Where a tab dropped at a point on the screen would be inserted.
    private func insertionIndex(atScreenPoint point: NSPoint) -> Int {
        guard let window else { return items.count }
        let x = convert(window.convertPoint(fromScreen: point), from: nil).x
        let index = Int(((x - Self.leadingInset) / tabWidth(count: items.count)).rounded())
        return min(max(index, 0), items.count)
    }

    /// The tab bar under a point on the screen, if the frontmost window there has one.
    private static func bar(atScreenPoint point: NSPoint) -> TabBarView? {
        for window in NSApp.orderedWindows where window.isVisible && !window.ignoresMouseEvents {
            guard window.frame.insetBy(dx: 0, dy: -slack).contains(point) else { continue }
            guard let bar = bars.allObjects.first(where: { $0.window === window }) else { return nil }
            let frame = window.convertToScreen(bar.convert(bar.bounds, to: nil))
            return frame.insetBy(dx: 0, dy: -slack).contains(point) ? bar : nil
        }
        return nil
    }

    fileprivate func itemMouseDown(_ id: TabID, _ event: NSEvent) {
        guard let view = views[id], let index = items.firstIndex(where: { $0.id == id }) else { return }
        drag = Drag(
            id: id, originalIndex: index,
            grabOffset: view.convert(event.locationInWindow, from: nil).x,
            start: event.locationInWindow)
        if id != selected { delegate?.tabBar(self, select: id) }

        // Follow the pointer here until the button comes up. Events sent to
        // the tab's own view stop once that view is hidden for a tear-off.
        window?.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking
        ) { [weak self] event, stop in
            MainActor.assumeIsolated {
                guard let self, let event, self.drag != nil else {
                    stop.pointee = true
                    return
                }
                if event.type == .leftMouseUp {
                    self.itemMouseUp(id, event)
                    stop.pointee = true
                } else {
                    self.itemMouseDragged(id, event)
                }
            }
        }
        // Whatever ended the loop, nothing is left half dragged.
        if drag != nil { itemMouseUp(id, event) }
    }

    private func itemMouseDragged(_ id: TabID, _ event: NSEvent) {
        guard var drag, drag.id == id, let view = views[id] else { return }
        defer { if self.drag != nil { self.drag = drag } }

        if !drag.started {
            let moved = hypot(event.locationInWindow.x - drag.start.x, event.locationInWindow.y - drag.start.y)
            guard moved > 4 else { return }
            drag.started = true
            self.drag = drag
            // Keep the moving tab above its neighbors.
            addSubview(view, positioned: .below, relativeTo: dropIndicator)
        }

        let screenPoint = NSEvent.mouseLocation
        let over = Self.bar(atScreenPoint: screenPoint)

        if over === self {
            if drag.isDetached {
                drag.ghost?.orderOut(nil)
                drag.ghost = nil
                view.isHidden = false
            }
            setTarget(nil, for: &drag, at: screenPoint)
            self.drag = drag
            let point = convert(event.locationInWindow, from: nil)
            let width = view.frame.width
            let x = min(max(point.x - drag.grabOffset, Self.leadingInset), bounds.width - width)
            view.frame.origin.x = x

            let target = slot(forCenter: x + width / 2, count: items.count)
            if let current = items.firstIndex(where: { $0.id == id }), current != target {
                items.insert(items.remove(at: current), at: target)
                updateSeparators()
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                layoutTabs(animated: true)
            }
            return
        }

        if !drag.isDetached {
            drag.ghost = makeGhost(of: view)
            view.isHidden = true
            self.drag = drag
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                layoutTabs(animated: true)
            }
        }
        if let ghost = drag.ghost {
            ghost.setFrameOrigin(
                NSPoint(x: screenPoint.x - drag.grabOffset, y: screenPoint.y - ghost.frame.height / 2))
        }
        setTarget(over, for: &drag, at: screenPoint)
    }

    /// Marks where the tab would land in another window's bar.
    private func setTarget(_ target: TabBarView?, for drag: inout Drag, at screenPoint: NSPoint) {
        if let old = drag.target, old !== target {
            old.dropIndex = nil
            old.layoutTabs(animated: false)
        }
        drag.target = target
        if let target {
            target.dropIndex = target.insertionIndex(atScreenPoint: screenPoint)
            target.layoutTabs(animated: false)
        }
    }

    private func itemMouseUp(_ id: TabID, _ event: NSEvent) {
        guard let drag, drag.id == id else { return }
        let screenPoint = NSEvent.mouseLocation
        let target = drag.target
        let targetIndex = target?.dropIndex
        target?.dropIndex = nil
        target?.layoutTabs(animated: false)
        drag.ghost?.orderOut(nil)
        views[id]?.isHidden = false
        self.drag = nil

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            layoutTabs(animated: true)
        }
        let pending = pendingUpdate
        pendingUpdate = nil

        if drag.started {
            if let target, let targetIndex {
                delegate?.tabBar(self, give: id, to: target, at: targetIndex)
                return
            } else if drag.isDetached {
                delegate?.tabBar(self, tearOff: id, at: screenPoint)
                return
            } else if let index = items.firstIndex(where: { $0.id == id }), index != drag.originalIndex {
                delegate?.tabBar(self, move: id, to: index)
                return
            }
        }
        // Nothing moved, so the delegate has no reason to send the tabs again.
        if let pending { update(items: pending.items, selected: pending.selected) }
    }

    fileprivate func itemClose(_ id: TabID) {
        delegate?.tabBar(self, close: id)
    }

    /// A floating picture of a tab, to follow the pointer between windows.
    private func makeGhost(of view: TabItemView) -> NSWindow {
        let size = view.bounds.size
        let image = NSImage(size: size)
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            image.addRepresentation(bitmap)
        }
        let ghost = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        ghost.isOpaque = false
        ghost.backgroundColor = .clear
        ghost.hasShadow = true
        ghost.level = .floating
        ghost.ignoresMouseEvents = true
        ghost.alphaValue = 0.9
        ghost.isReleasedWhenClosed = false
        ghost.contentView = NSImageView(image: image)
        ghost.orderFront(nil)
        return ghost
    }
}

/// One tab in the bar.
@MainActor
private final class TabItemView: NSView {
    let id: TabID
    private weak var bar: TabBarView?
    private let label = TabLabel(labelWithString: "")
    private let closeButton: NSButton
    private var isHovered = false { didSet { refresh() } }

    var title: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            setAccessibilityLabel(newValue)
        }
    }

    var isSelected = false { didSet { refresh() } }

    var font: NSFont {
        get { label.font ?? .systemFont(ofSize: 13) }
        set {
            label.font = newValue
            needsLayout = true
        }
    }

    init(id: TabID, bar: TabBarView) {
        self.id = id
        self.bar = bar
        let image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab") ?? NSImage()
        closeButton = NSButton(image: image, target: nil, action: nil)
        super.init(frame: .zero)

        label.lineBreakMode = .byTruncatingTail
        addSubview(label)

        closeButton.isBordered = false
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.target = self
        closeButton.action = #selector(close)
        addSubview(closeButton)

        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // A press on a tab drags the tab, not the window.
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The label must not take the press that selects or drags the tab.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === closeButton ? hit : self
    }

    var showsSeparator = false { didSet { needsDisplay = true } }

    /// How far a tab's feet flare out at the bottom.
    private static let flare: CGFloat = 6
    /// How round the top corners of the selected tab are.
    private static let cornerRadius: CGFloat = 10
    private static let topInset = TabBarView.topGap

    private func refresh() {
        // A tab that is not selected has no shape of its own: it is part of
        // the bar, and the pointer only brightens its text.
        let white: CGFloat = isSelected ? 0.93 : isHovered ? 0.82 : 0.62
        label.textColor = NSColor(calibratedWhite: white, alpha: 1)
        closeButton.contentTintColor = NSColor(calibratedWhite: isSelected || isHovered ? 0.8 : 0.55, alpha: 1)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let body = bounds.insetBy(dx: Self.flare, dy: 0)
        let middle = (bounds.height - Self.topInset) / 2
        closeButton.frame = NSRect(x: body.maxX - 24, y: middle - 7, width: 14, height: 14)
        let height = label.intrinsicContentSize.height
        label.frame = NSRect(
            x: body.minX + 12, y: middle - height / 2, width: max(body.width - 44, 0), height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let flare = Self.flare
        let top = bounds.height - Self.topInset
        if isSelected {
            // Rounded at the top, flaring out at the bottom into the strip.
            let radius = Self.cornerRadius
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0, y: 0))
            path.appendArc(from: NSPoint(x: flare, y: 0), to: NSPoint(x: flare, y: flare), radius: flare)
            path.appendArc(from: NSPoint(x: flare, y: top), to: NSPoint(x: flare + radius, y: top), radius: radius)
            path.appendArc(
                from: NSPoint(x: bounds.width - flare, y: top), to: NSPoint(x: bounds.width - flare, y: top - radius),
                radius: radius)
            path.appendArc(
                from: NSPoint(x: bounds.width - flare, y: 0), to: NSPoint(x: bounds.width, y: 0), radius: flare)
            path.close()
            TabBarView.tabColor.setFill()
            path.fill()
        } else if showsSeparator {
            NSColor(calibratedWhite: 0.3, alpha: 1).setFill()
            NSRect(x: bounds.width - 0.5, y: 8, width: 1, height: top - 16).fill()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseDown(with event: NSEvent) { bar?.itemMouseDown(id, event) }

    // A middle click closes the tab.
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { bar?.itemClose(id) }
    }

    @objc private func close() { bar?.itemClose(id) }
}

/// A title that leaves presses to its tab. A plain label counts as empty
/// title bar, so a drag that starts on it would move the window.
private final class TabLabel: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
}
