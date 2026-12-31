import AppKit
import TTYrantKit

struct TabBarItem: Equatable {
    /// What runs in the tab's active pane, shown as the tab's icon.
    enum Kind: Equatable {
        case terminal
        case agent
        case query
        case review
        case design
        case view
        case ddl
        case tableList
        case subagent
        case routine
        case macro
    }

    let id: TabID
    var title: String
    var kind: Kind = .terminal
    /// How an agent in one of the tab's panes calls for the user, the most
    /// urgent if several do.
    var attention: Attention?
    /// How a command ended in one of the tab's panes while the tab was out of view.
    var command: CommandOutcome?
    /// A query in one of the tab's panes has a transaction open.
    var hasTransaction = false

    /// The dot before the title: an agent calling first, then a finished command,
    /// then an open transaction.
    var dot: ThemePart? { attention?.part ?? command?.part ?? (hasTransaction ? .warning : nil) }

    /// The selected tab is one shape with the app's border.
    @MainActor func dotColor(isSelected: Bool) -> NSColor? {
        dot.map { .part($0, on: isSelected ? .border : .panel) }
    }

    /// What the dot says, for VoiceOver.
    var dotMeaning: String? {
        if attention != nil { return "An agent here needs you" }
        return switch command {
        case .succeeded: "A command finished"
        case .failed: "A command failed"
        case nil: hasTransaction ? "A transaction is open" : nil
        }
    }
}

extension TabBarItem.Kind {
    var title: String {
        switch self {
        case .terminal: "Terminal"
        case .query: "Query"
        case .agent: "Agent"
        case .review: "Review"
        case .design: "Table"
        case .view: "View"
        case .ddl: "DDL"
        case .tableList: "Tables"
        case .subagent: "Subagent"
        case .routine: "Function"
        case .macro: "Macro"
        }
    }

    var icon: Icon {
        switch self {
        case .terminal: .terminal
        case .query: .database
        case .agent: .sparkle
        case .review: .taskList
        case .design: .table
        case .view: .pictureInPicture
        case .ddl: .document
        case .tableList: .list
        case .subagent: .stack
        case .routine: .function
        case .macro: .play
        }
    }

    /// The icon, at `size` points: a template in the color of the title.
    @MainActor func image(size: CGFloat) -> NSImage { icon.image(size: size, description: title) }
}

@MainActor
protocol TabBarDelegate: AnyObject {
    func tabBar(_ bar: TabBarView, select id: TabID)
    func tabBar(_ bar: TabBarView, close id: TabID)
    func tabBar(_ bar: TabBarView, move id: TabID, to index: Int)
    func tabBarNewTab(_ bar: TabBarView)
    func tabBarGoBack(_ bar: TabBarView)
    func tabBarGoForward(_ bar: TabBarView)
    /// The count of tabs was clicked.
    func tabBarSearchTabs(_ bar: TabBarView)
    /// The tab was dropped away from every tab bar, at a point on the screen.
    func tabBar(_ bar: TabBarView, tearOff id: TabID, at screenPoint: NSPoint)
    /// The tab was dropped on another window's tab bar.
    func tabBar(_ bar: TabBarView, give id: TabID, to target: TabBarView, at index: Int)
    /// What a right click on a tab offers.
    func tabBar(_ bar: TabBarView, menuFor id: TabID) -> NSMenu?
    /// What the card under a tab says while the pointer is over the tab,
    /// nil for no card. Asked again while the card is on show.
    func tabBar(_ bar: TabBarView, cardFor id: TabID) -> TabCard?
    /// A tab dragged off the bar is over this point, or nil once it is
    /// back on a bar or let go: somewhere outside the bar may want to show
    /// it would take the tab.
    func tabBar(_ bar: TabBarView, hoverOutsideAt screenPoint: NSPoint?)
    /// A tab was let go off every bar. True when something there took it;
    /// otherwise it tears off into a window of its own.
    func tabBar(_ bar: TabBarView, drop id: TabID, outsideAt screenPoint: NSPoint) -> Bool
}

/// The window's tab strip. A tab follows the pointer while it is dragged:
/// along the bar to reorder, and as a floating copy once it leaves the bar,
/// to drop on another window's bar or anywhere else for a window of its own.
@MainActor
final class TabBarView: NSView {
    static let height: CGFloat = 44
    /// Room for the window's close, minimize and zoom buttons.
    private static let windowButtonsWidth: CGFloat = 78
    private static let historyButtonWidth: CGFloat = 26
    /// Where the tabs start: after the window's buttons, Back and Forward.
    static let leadingInset = windowButtonsWidth + 2 * historyButtonWidth + 6
    private static let maximumTabWidth: CGFloat = 240
    /// Tabs shrink to this and no further: past it the bar scrolls.
    static let minimumTabWidth: CGFloat = 160
    private static let addButtonWidth: CGFloat = 32
    private static let listButtonWidth: CGFloat = 56
    /// How wide the fade is where tabs run on past an edge of the bar.
    private static let fadeWidth: CGFloat = 24
    /// How near an edge a dragged tab scrolls the bar.
    private static let autoScrollZone: CGFloat = 36
    static let stripHeight: CGFloat = 5
    /// The gap between the top of the window and the top of a tab.
    static let topGap: CGFloat = 5
    /// How far below the top of the window the middle of a tab is.
    static var tabCenterFromTop: CGFloat { topGap + (height - topGap - stripHeight) / 2 }
    /// How far above or below a bar the pointer still counts as on it.
    private static let slack: CGFloat = 14

    weak var delegate: TabBarDelegate?
    /// The color of the line along the top of the selected tab, if any:
    /// the workspace in view's own color.
    var accent: NSColor? {
        didSet {
            guard accent != oldValue else { return }
            views.values.forEach { $0.accent = accent }
        }
    }

    private static let bars = NSHashTable<TabBarView>.weakObjects()

    private var items: [TabBarItem] = []
    private var selected: TabID?
    private var views: [TabID: TabItemView] = [:]
    /// The font of the tab titles.
    /// Repaints the bar in the window's colors, which follow the theme.
    func paintChrome() {
        layer?.backgroundColor = NSColor.part(.tabBar).cgColor
        strip.layer?.backgroundColor = ChromeColors.shared.border.cgColor
        dropIndicator.layer?.backgroundColor = NSColor.part(.accent).cgColor
        for button in [addButton, backButton, forwardButton] { button.contentTintColor = NSColor.part(.secondaryText) }
        // Their text turns over with a light theme.
        views.values.forEach { $0.refresh() }
        refreshCard()
        leadingFade.needsDisplay = true
        trailingFade.needsDisplay = true
    }

    var font = NSFont.systemFont(ofSize: 13) {
        didSet { views.values.forEach { $0.font = font } }
    }
    private let addButton: NSButton
    /// Through where the panes and the side panels have been.
    let backButton = NSButton(image: Icon.chevronLeft.image(description: "Back"), target: nil, action: nil)
    let forwardButton = NSButton(image: Icon.chevronRight.image(description: "Forward"), target: nil, action: nil)
    /// Lists every tab, to jump to one; shown only when they do not all fit.
    private let listButton = TabCountButton()
    /// Holds the tabs. Its bounds start at the scroll offset, so the tabs
    /// are placed in the coordinates of the whole row.
    private let clip = TabClipView()
    private let leadingFade = EdgeFadeView(edge: .minX)
    private let trailingFade = EdgeFadeView(edge: .maxX)
    private let dropIndicator = NSView()
    private let strip = NSView()
    /// How far the row of tabs is scrolled.
    private(set) var scrollOffset: CGFloat = 0
    /// The selected tab is brought into view at the next layout.
    private var revealSelected = false
    private var dropIndex: Int?
    private var drag: Drag?
    /// The tab being dragged, if one is.
    var draggedTab: TabID? { drag?.id }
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
        let image = Icon.add.image(description: "New Tab")
        addButton = NSButton(image: image, target: nil, action: nil)
        super.init(frame: frame)
        wantsLayer = true

        // The selected tab flares into this strip, which runs to both edges
        // of the window: the tab is joined to the window, as in Chrome.
        strip.wantsLayer = true
        addSubview(strip)
        paintChrome()

        addButton.isBordered = false
        addButton.toolTip = "New Tab"
        addButton.contentTintColor = NSColor.part(.secondaryText)
        addButton.target = self
        addButton.action = #selector(addTab)
        addSubview(addButton)

        for (button, title, action) in [
            (backButton, "Back", #selector(goBack)), (forwardButton, "Forward", #selector(goForward)),
        ] {
            button.isBordered = false
            button.toolTip = title
            button.target = self
            button.action = action
            button.isEnabled = false
            addSubview(button)
        }

        listButton.onClick = { [weak self] in
            guard let self else { return }
            delegate?.tabBarSearchTabs(self)
        }
        listButton.isHidden = true
        addSubview(listButton)

        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        addSubview(clip)
        addSubview(leadingFade)
        addSubview(trailingFade)

        dropIndicator.wantsLayer = true
        dropIndicator.layer?.backgroundColor = NSColor.part(.accent).cgColor
        dropIndicator.isHidden = true
        clip.addSubview(dropIndicator)

        Self.bars.add(self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidResignActive), name: NSApplication.didResignActiveNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // The window is not movable by its title bar (see the window controller),
    // so the empty part of the bar starts the move itself.
    override var mouseDownCanMoveWindow: Bool { false }

    /// Under a sheet the tabs take no clicks: the window stays as it is
    /// until the sheet is answered.
    override func hitTest(_ point: NSPoint) -> NSView? {
        window?.attachedSheet == nil ? super.hitTest(point) : nil
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }

    @objc private func goBack() { delegate?.tabBarGoBack(self) }
    @objc private func goForward() { delegate?.tabBarGoForward(self) }

    /// Dims the button of a way there is nothing in.
    func show(canGoBack: Bool, canGoForward: Bool) {
        backButton.isEnabled = canGoBack
        forwardButton.isEnabled = canGoForward
    }

    @objc private func addTab() { delegate?.tabBarNewTab(self) }

    /// Scrolls the selected tab into view, as when it is chosen again.
    func scrollToSelected() {
        revealSelected = true
        needsLayout = true
    }

    // A wheel or a swipe scrolls the tabs sideways.
    override func scrollWheel(with event: NSEvent) {
        let horizontal = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        var delta = horizontal ? -event.scrollingDeltaX : -event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas { delta *= 12 }
        guard delta != 0, maximumScrollOffset > 0 else { return super.scrollWheel(with: event) }
        scroll(to: scrollOffset + delta)
    }

    // MARK: Contents

    func update(items: [TabBarItem], selected: TabID?) {
        // A drag owns the order until it ends.
        guard drag == nil else {
            pendingUpdate = (items, selected)
            return
        }
        if selected != self.selected || items.map(\.id) != self.items.map(\.id) { revealSelected = true }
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
            view.kind = item.kind
            view.dotColor = item.dotColor(isSelected: item.id == selected)
            view.dotMeaning = item.dotMeaning
            view.isSelected = item.id == selected
            view.accent = accent
        }
        updateSeparators()
        layoutTabs(animated: false)
        refreshCard()
    }

    // MARK: Card

    /// How long the pointer rests on a tab before its card shows.
    static let cardDelay: TimeInterval = 0.5
    /// How soon after one card the next shows without that wait: the pointer
    /// went on to another tab.
    static let cardCarry: TimeInterval = 0.4

    private let cardPopup = TabCardPopup()
    /// The tab whose card is on show.
    private(set) var cardTab: TabID?
    /// What the card on show says, and where it is on the screen.
    var card: TabCard? { cardPopup.card }
    var cardFrame: NSRect? { cardPopup.frame }
    /// The tab the pointer is over.
    private var hoveredTab: TabID?
    private var cardWait: Timer?
    /// Asks for the card again each second it is on show: times in it count.
    private var cardClock: Timer?
    private var cardClosed: Date?
    /// Sees the presses and keys that put the card away.
    private var cardMonitor: Any?

    fileprivate func itemHover(_ id: TabID, inside: Bool) {
        guard inside else {
            // Going from one tab to the next, the next may have said so first.
            guard hoveredTab == id else { return }
            hoveredTab = nil
            updateSeparators()
            closeCard()
            return
        }
        hoveredTab = id
        updateSeparators()
        cardWait?.invalidate()
        cardWait = nil
        // The tab in view has nothing to tell that is not already seen.
        guard NSApplication.shared.isActive, id != selected, drag == nil, window?.attachedSheet == nil else {
            closeCard()
            return
        }
        if cardPopup.isOpen || cardClosed.map({ Date().timeIntervalSince($0) < Self.cardCarry }) == true {
            showCard(for: id)
        } else {
            watchForCardEnd()
            cardWait = Timer.scheduledTimer(withTimeInterval: Self.cardDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.showCard(for: id) }
            }
        }
    }

    /// Shows the card of a tab under it, or the card as it now is when it
    /// is on show already. The selected tab has none.
    func showCard(for id: TabID) {
        cardWait?.invalidate()
        cardWait = nil
        guard id != selected, drag == nil, let window, let view = views[id],
            let card = delegate?.tabBar(self, cardFor: id)
        else {
            closeCard()
            return
        }
        // Under the part of the tab that is in view, clear of the bar.
        let seen = view.convert(view.bounds, to: self).intersection(clipFrame)
        guard !seen.isEmpty else {
            closeCard()
            return
        }
        let anchor = window.convertToScreen(convert(NSRect(x: seen.minX, y: 0, width: seen.width, height: bounds.height), to: nil))
        cardPopup.show(card, under: anchor, of: window, font: font)
        cardTab = id
        watchForCardEnd()
        if cardClock == nil {
            cardClock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshCard() }
            }
        }
    }

    /// Asks again what the card on show says: something in it changed.
    func refreshCard() {
        guard let cardTab else { return }
        showCard(for: cardTab)
    }

    /// Puts the card away, and gives up the wait for one. The pointer has
    /// to leave the tab and come back for another.
    func closeCard() {
        cardWait?.invalidate()
        cardWait = nil
        cardClock?.invalidate()
        cardClock = nil
        if let cardMonitor { NSEvent.removeMonitor(cardMonitor) }
        cardMonitor = nil
        guard cardTab != nil else { return }
        cardTab = nil
        cardClosed = Date()
        cardPopup.close()
    }

    /// A press, a key or a scroll anywhere in the app ends the card. They
    /// go on to where they were going.
    private func watchForCardEnd() {
        guard cardMonitor == nil else { return }
        let ends: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        cardMonitor = NSEvent.addLocalMonitorForEvents(matching: ends) { [weak self] event in
            MainActor.assumeIsolated { self?.closeCard() }
            return event
        }
    }

    @objc private func appDidResignActive() { closeCard() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { closeCard() }
    }

    /// A hairline sits between two tabs when neither is the selected one.
    private func updateSeparators() {
        for (index, item) in items.enumerated() {
            let next = index + 1 < items.count ? items[index + 1].id : nil
            // Nor beside the tab under the pointer, which has a shape of its own.
            views[item.id]?.showsSeparator =
                item.id != selected && next != selected && next != nil && item.id != hoveredTab && next != hoveredTab
        }
    }

    private func makeItemView(_ id: TabID) -> TabItemView {
        let view = TabItemView(id: id, bar: self)
        view.font = font
        views[id] = view
        clip.addSubview(view, positioned: .below, relativeTo: dropIndicator)
        return view
    }

    override func layout() {
        super.layout()
        layoutTabs(animated: false)
    }

    /// The room for tabs when the bar does not scroll.
    private var room: CGFloat { bounds.width - Self.leadingInset - Self.addButtonWidth }

    private func tabWidth(count: Int) -> CGFloat {
        min(Self.maximumTabWidth, max(Self.minimumTabWidth, room / CGFloat(max(count, 1))))
    }

    /// The tabs do not all fit, so the bar scrolls and offers the list.
    var overflows: Bool { CGFloat(items.count) * Self.minimumTabWidth > room + 0.5 }

    /// The part of the bar the tabs are seen through, in the bar's coordinates.
    private var clipFrame: NSRect {
        let trailing = overflows ? Self.addButtonWidth + Self.listButtonWidth : 0
        return NSRect(
            x: Self.leadingInset, y: Self.stripHeight,
            width: max(bounds.width - Self.leadingInset - trailing, 0), height: bounds.height - Self.stripHeight)
    }

    private var maximumScrollOffset: CGFloat {
        max(CGFloat(shown.count) * tabWidth(count: shown.count) - clipFrame.width, 0)
    }

    private func scroll(to offset: CGFloat) {
        let offset = min(max(offset, 0), maximumScrollOffset).rounded()
        guard offset != scrollOffset else { return }
        // The tab its card is under moves away.
        closeCard()
        scrollOffset = offset
        applyScroll()
    }

    private func applyScroll() {
        clip.setBoundsOrigin(NSPoint(x: scrollOffset, y: 0))
        leadingFade.isHidden = scrollOffset <= 0
        trailingFade.isHidden = scrollOffset >= maximumScrollOffset
    }

    /// The offset that shows the tab at `index` whole, clear of the fades
    /// where tabs run on past the edge, scrolling as little as it can.
    static func offset(
        revealing index: Int, width: CGFloat, visible: CGFloat, current: CGFloat, maximum: CGFloat
    ) -> CGFloat {
        let margin = min(fadeWidth, max((visible - width) / 2, 0))
        let start = CGFloat(index) * width
        var offset = current
        if start - margin < offset { offset = start - margin }
        if start + width + margin > offset + visible { offset = start + width + margin - visible }
        return min(max(offset, 0), maximum)
    }

    /// Tabs in the bar now: all of them, less one that is floating.
    private var shown: [TabBarItem] {
        guard let drag, drag.isDetached else { return items }
        return items.filter { $0.id != drag.id }
    }

    private func layoutTabs(animated: Bool) {
        let shown = shown
        let width = tabWidth(count: shown.count)
        let overflows = overflows
        let clipFrame = clipFrame
        let height = bounds.height - Self.stripHeight
        clip.frame = clipFrame
        for (index, item) in shown.enumerated() {
            let frame = NSRect(x: CGFloat(index) * width, y: 0, width: width, height: height)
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

        // Level with the tab titles: right after the last tab, or pinned at
        // the end of the bar when the tabs run past it.
        let buttonHeight = bounds.height - Self.stripHeight - Self.topGap
        let addX = overflows ? clipFrame.maxX : Self.leadingInset + CGFloat(shown.count) * width
        addButton.frame = NSRect(x: addX, y: Self.stripHeight, width: Self.addButtonWidth, height: buttonHeight)
        for (index, button) in [backButton, forwardButton].enumerated() {
            button.frame = NSRect(
                x: Self.windowButtonsWidth + CGFloat(index) * Self.historyButtonWidth, y: Self.stripHeight,
                width: Self.historyButtonWidth, height: buttonHeight)
        }
        listButton.frame = NSRect(
            x: addX + Self.addButtonWidth, y: Self.stripHeight, width: Self.listButtonWidth, height: buttonHeight)
        listButton.isHidden = !overflows
        listButton.count = items.count

        if revealSelected, drag == nil, let index = shown.firstIndex(where: { $0.id == selected }) {
            revealSelected = false
            scrollOffset = Self.offset(
                revealing: index, width: width, visible: clipFrame.width, current: scrollOffset,
                maximum: maximumScrollOffset)
        }
        scrollOffset = min(max(scrollOffset, 0), maximumScrollOffset).rounded()
        applyScroll()
        leadingFade.frame = NSRect(x: clipFrame.minX, y: clipFrame.minY, width: Self.fadeWidth, height: height)
        trailingFade.frame = NSRect(
            x: clipFrame.maxX - Self.fadeWidth, y: clipFrame.minY, width: Self.fadeWidth, height: height)

        if let dropIndex {
            dropIndicator.frame = NSRect(x: CGFloat(dropIndex) * width - 1, y: 3, width: 2, height: height - 11)
        }
        dropIndicator.isHidden = dropIndex == nil
    }

    // MARK: Dragging

    /// The slot a tab centered at `x`, in the row's coordinates, belongs in, among `count` tabs.
    private func slot(forCenter x: CGFloat, count: Int) -> Int {
        let index = Int((x / tabWidth(count: count)).rounded(.down))
        return min(max(index, 0), max(count - 1, 0))
    }

    /// Where a tab dropped at a point on the screen would be inserted.
    private func insertionIndex(atScreenPoint point: NSPoint) -> Int {
        guard let window else { return items.count }
        let x = clip.convert(window.convertPoint(fromScreen: point), from: nil).x
        let index = Int((x / tabWidth(count: items.count)).rounded())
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
        closeCard()
        drag = Drag(
            id: id, originalIndex: index,
            grabOffset: view.convert(event.locationInWindow, from: nil).x,
            start: event.locationInWindow)
        if id != selected { delegate?.tabBar(self, select: id) }

        // Follow the pointer here until the button comes up. Events sent to
        // the tab's own view stop once that view is hidden for a tear-off.
        // Periodic events keep the bar scrolling while a tab is held still
        // near one of its edges.
        NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 1.0 / 60)
        defer { NSEvent.stopPeriodicEvents() }
        window?.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .periodic], timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { [weak self] event, stop in
            MainActor.assumeIsolated {
                guard let self, let event, self.drag != nil else {
                    stop.pointee = true
                    return
                }
                switch event.type {
                case .leftMouseUp:
                    self.itemMouseUp(id, event)
                    stop.pointee = true
                case .periodic:
                    self.autoScroll(id)
                default:
                    self.itemMouseDragged(id, at: event.locationInWindow)
                }
            }
        }
        // Whatever ended the loop, nothing is left half dragged.
        if drag != nil { itemMouseUp(id, event) }
    }

    /// Scrolls the bar while a tab dragged along it is held near an edge.
    private func autoScroll(_ id: TabID) {
        guard let drag, drag.id == id, drag.started, !drag.isDetached, let window,
            maximumScrollOffset > 0
        else { return }
        let location = window.mouseLocationOutsideOfEventStream
        let x = convert(location, from: nil).x
        let frame = clipFrame
        let zone = Self.autoScrollZone
        var step: CGFloat = 0
        if x < frame.minX + zone {
            step = -min((frame.minX + zone - x) / zone, 1) * 14
        } else if x > frame.maxX - zone {
            step = min((x - frame.maxX + zone) / zone, 1) * 14
        }
        guard step != 0 else { return }
        let before = scrollOffset
        scroll(to: scrollOffset + step)
        if scrollOffset != before { itemMouseDragged(id, at: location) }
    }

    private func itemMouseDragged(_ id: TabID, at location: NSPoint) {
        guard var drag, drag.id == id, let view = views[id] else { return }
        defer { if self.drag != nil { self.drag = drag } }

        if !drag.started {
            let moved = hypot(location.x - drag.start.x, location.y - drag.start.y)
            guard moved > 4 else { return }
            drag.started = true
            self.drag = drag
            // Keep the moving tab above its neighbors.
            clip.addSubview(view, positioned: .below, relativeTo: dropIndicator)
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
            delegate?.tabBar(self, hoverOutsideAt: nil)
            // In the row's coordinates, kept to the part of it in view.
            let point = clip.convert(location, from: nil)
            let width = view.frame.width
            let low = scrollOffset
            let high = min(scrollOffset + clip.frame.width, CGFloat(items.count) * width) - width
            let x = min(max(point.x - drag.grabOffset, low), max(high, low))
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
        delegate?.tabBar(self, hoverOutsideAt: over == nil ? screenPoint : nil)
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
        delegate?.tabBar(self, hoverOutsideAt: nil)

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
                if delegate?.tabBar(self, drop: id, outsideAt: screenPoint) == true { return }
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

    fileprivate func itemMenu(_ id: TabID) -> NSMenu? {
        delegate?.tabBar(self, menuFor: id)
    }

    /// Selects a tab without the mouse. Not under a sheet, as with a click.
    fileprivate func itemPress(_ id: TabID) -> Bool {
        guard window?.attachedSheet == nil else { return false }
        if id != selected { delegate?.tabBar(self, select: id) }
        return true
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
    private let icon = NSImageView()
    private static let iconSize: CGFloat = 14

    var kind: TabBarItem.Kind? {
        didSet {
            guard kind != oldValue else { return }
            icon.image = kind?.image(size: Self.iconSize)
            describe()
            refresh()
        }
    }
    private let closeButton: NSButton
    private var isHovered = false { didSet { refresh() } }

    var title: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            describe()
        }
    }

    /// What the dot before the title says, if there is one.
    var dotMeaning: String? { didSet { if dotMeaning != oldValue { describe() } } }

    /// What the icon stands for, and the title, which the tab may cut short.
    private func describe() {
        setAccessibilityLabel([title, dotMeaning].compactMap { $0 }.joined(separator: ", "))
        // The card under the tab says the rest to the eye.
        showTip()
        setAccessibilityHelp([kind?.title, title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": "))
    }

    var isSelected = false {
        didSet {
            refresh()
            showTip()
        }
    }

    /// The selected tab has no card, so its tooltip is the one place its
    /// whole title can be read when the tab cuts it short.
    private var isLaidOut = false

    private func showTip() {
        // Before the tab is laid out its label has no room of its own, and nothing is cut.
        let isCut = isLaidOut && (label.cell?.cellSize.width ?? 0) > label.frame.width + 0.5
        toolTip = isSelected && isCut ? title : nil
    }
    /// Drawn along the top of the tab while it is the selected one.
    var accent: NSColor? { didSet { if accent != oldValue { needsDisplay = true } } }
    /// Shows a dot before the title, in this color.
    var dotColor: NSColor? {
        didSet {
            guard dotColor != oldValue else { return }
            needsLayout = true
            needsDisplay = true
        }
    }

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
        let image = Icon.dismiss.image(size: 14, description: "Close Tab")
        closeButton = NSButton(image: image, target: nil, action: nil)
        super.init(frame: .zero)

        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        icon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(icon)

        closeButton.isBordered = false
        closeButton.toolTip = "Close Tab"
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
    override func menu(for event: NSEvent) -> NSMenu? { bar?.itemMenu(id) }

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
    /// How round the shape under the pointer is, on a tab that is not selected.
    private static let hoverRadius: CGFloat = 9
    private static let topInset = TabBarView.topGap

    func refresh() {
        // A tab that is not selected is part of the bar. Under the pointer
        // its text brightens and it gets a rounded shape, as in Chrome.
        let part: ThemePart = isSelected || isHovered ? .text : .secondaryText
        // The selected tab is one shape with the app's border.
        let color = NSColor.part(part, on: isSelected ? .border : .panel)
        label.textColor = color
        icon.contentTintColor = color
        closeButton.contentTintColor = color
        setAccessibilityValue(isSelected)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let body = bounds.insetBy(dx: Self.flare, dy: 0)
        let middle = (bounds.height - Self.topInset) / 2
        closeButton.frame = NSRect(x: body.maxX - 24, y: middle - 7, width: 14, height: 14)
        let size = Self.iconSize
        icon.frame = NSRect(x: body.minX + 11, y: (middle - size / 2).rounded(), width: size, height: size)
        let height = label.intrinsicContentSize.height
        let lead = 11 + size + 6 + (dotColor != nil ? 12 : 0)
        label.frame = NSRect(
            x: body.minX + lead, y: middle - height / 2, width: max(body.width - lead - 32, 0), height: height)
        isLaidOut = true
        showTip()
    }

    override func draw(_ dirtyRect: NSRect) {
        let flare = Self.flare
        let top = bounds.height - Self.topInset
        defer {
            if let dotColor {
                dotColor.setFill()
                let x = flare + 11 + Self.iconSize + 5
                NSBezierPath(ovalIn: NSRect(x: x, y: top / 2 - 3.5, width: 7, height: 7)).fill()
            }
        }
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
            ChromeColors.shared.border.setFill()
            path.fill()
            if let accent {
                accent.setFill()
                let line = NSRect(x: flare + radius, y: top - 2, width: bounds.width - 2 * (flare + radius), height: 2)
                NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
            }
        } else if isHovered {
            // Clear of the strip below and of the tabs beside it.
            let shape = NSRect(x: flare - 2, y: 3, width: bounds.width - 2 * (flare - 2), height: top - 3)
            NSColor.part(.rowHover).setFill()
            NSBezierPath(roundedRect: shape, xRadius: Self.hoverRadius, yRadius: Self.hoverRadius).fill()
        } else if showsSeparator {
            NSColor.part(.faintText).setFill()
            NSRect(x: bounds.width - 0.5, y: 8, width: 1, height: top - 16).fill()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(.activeAlways)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        bar?.itemHover(id, inside: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        bar?.itemHover(id, inside: false)
    }

    override func mouseDown(with event: NSEvent) {
        // A control-click is a right click, not the start of a drag.
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        bar?.itemMouseDown(id, event)
    }

    override func accessibilityPerformPress() -> Bool { bar?.itemPress(id) ?? false }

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

/// Holds the tabs and clips them to the bar. Its empty part is the bar's:
/// a press there moves the window.
private final class TabClipView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Fades the tabs into the bar where they run on past one of its edges.
private final class EdgeFadeView: NSView {
    private let edge: NSRectEdge

    init(edge: NSRectEdge) {
        self.edge = edge
        super.init(frame: .zero)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let bar = NSColor.part(.tabBar)
        let gradient = NSGradient(starting: bar, ending: bar.withAlphaComponent(0))
        gradient?.draw(in: bounds, angle: edge == .minX ? 0 : 180)
    }
}

extension CommandOutcome {
    /// The color of the dot that shows it on a tab.
    var part: ThemePart {
        switch self {
        case .succeeded: .success
        case .failed: .failure
        }
    }
    /// On the panels.
    @MainActor var color: NSColor { .part(part) }
}

extension Attention {
    /// The color of the dot, border or badge that shows it.
    var part: ThemePart {
        switch self {
        case .unread: .unread
        case .blocked: .blocked
        }
    }
    /// On the panels.
    @MainActor var color: NSColor { .part(part) }
}

/// A menu item that runs a closure.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}
