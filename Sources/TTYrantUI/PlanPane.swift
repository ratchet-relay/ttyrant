import AppKit
import DatabaseDriver

/// A plan in place of the result grid: its graph or its tree, its costliest
/// steps above that, and beside the graph what the server says of the step picked.
@MainActor
final class PlanPane: NSView {
    enum Mode: String, CaseIterable {
        case graph, tree
    }

    private static let modeKey = "planView"
    private static let zooms: ClosedRange<CGFloat> = 0.25...2
    /// A plan is not made smaller than this to fit: it could not be read.
    private static let leastFit: CGFloat = 0.8

    let graphView = PlanGraphView()
    let outline = PlanOutline()
    let graphScroll = NSScrollView()
    let modeSwitch = NSSegmentedControl(labels: ["Graph", "Tree"], trackingMode: .selectOne, target: nil, action: nil)
    let costliest = PlanCostliest()
    private let zoomOutButton = ToolbarButton(icon: .subtract, help: "Zoom out")
    private let zoomInButton = ToolbarButton(icon: .add, help: "Zoom in")
    private let fitButton = NSButton(title: "Fit", target: nil, action: nil)
    private let strip: ToolbarStrip
    private let detailScroll = NSScrollView()
    let detailText = NSTextView()
    /// What can be done with the SQL of the advice on the step picked.
    let copyButton = NSButton(title: "Copy SQL", target: nil, action: nil)
    let openButton = NSButton(title: "Open in Query Tab", target: nil, action: nil)
    private let pasteboard: NSPasteboard
    /// Opens the SQL of advice in a tab, where it does not run by itself.
    var onOpenSQL: ((String) -> Void)?
    private let defaults: UserDefaults?
    /// Until the user zooms, scrolls, folds or picks a step, the graph is fitted to the pane.
    private var followsSize = true
    private var fittedSize = NSSize.zero
    /// Waits to show the details of a step that may be clicked again.
    private(set) var opening: Task<Void, Never>?
    private var font = NSFont.systemFont(ofSize: 12)
    private var textColor = NSColor.textColor
    private var background = NSColor.textBackgroundColor

    init(defaults: UserDefaults? = .standard, pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.defaults = defaults
        strip = ToolbarStrip(
            RowView(leading: [modeSwitch], flexible: costliest, trailing: [zoomOutButton, zoomInButton, fitButton], spacing: 6),
            padding: NSSize(width: 8, height: 2), rowHeight: zoomInButton.fittingSize.height)
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    private func build() {
        modeSwitch.controlSize = .small
        modeSwitch.target = self
        modeSwitch.action = #selector(modeChosen)
        modeSwitch.setAccessibilityLabel("Show the plan as")
        let saved = defaults?.string(forKey: Self.modeKey).flatMap(Mode.init) ?? .graph
        modeSwitch.selectedSegment = Mode.allCases.firstIndex(of: saved) ?? 0
        fitButton.controlSize = .small
        fitButton.bezelStyle = .rounded
        fitButton.toolTip = "Show as much of the plan as can be read"
        for (button, action) in [
            (zoomOutButton, #selector(zoomOut)), (zoomInButton, #selector(zoomIn)), (fitButton, #selector(fitChosen)),
        ] as [(NSButton, Selector)] {
            button.target = self
            button.action = action
        }
        costliest.onPick = { [weak self] in self?.go(to: $0) }

        graphScroll.contentView = CenteringClipView()
        graphScroll.documentView = graphView
        graphScroll.hasVerticalScroller = true
        graphScroll.hasHorizontalScroller = true
        graphScroll.autohidesScrollers = true
        graphScroll.borderType = .noBorder
        graphScroll.allowsMagnification = true
        graphScroll.minMagnification = Self.zooms.lowerBound
        graphScroll.maxMagnification = Self.zooms.upperBound
        graphView.onSelect = { [weak self] in self?.selected($0, mayClickAgain: $1) }
        graphView.onArrange = { [weak self] in self?.movedByHand() }
        // A mouse's wheel may only say that it scrolled.
        for name in [
            NSScrollView.willStartLiveMagnifyNotification, NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(movedByHand), name: name, object: graphScroll)
        }

        detailText.isEditable = false
        detailText.isRichText = false
        detailText.textContainerInset = NSSize(width: 8, height: 10)
        detailText.isVerticallyResizable = true
        detailText.autoresizingMask = [.width]
        detailText.textContainer?.widthTracksTextView = true
        detailScroll.documentView = detailText
        detailScroll.hasVerticalScroller = true
        detailScroll.autohidesScrollers = true
        detailScroll.borderType = .noBorder
        detailScroll.isHidden = true
        for (button, action) in [(copyButton, #selector(copySQL)), (openButton, #selector(openSQL))] {
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        for view in [strip, graphScroll, detailScroll, copyButton, openButton, outline.scrollView] { addSubview(view) }
        placeMode()
    }

    var mode: Mode { Mode.allCases[max(modeSwitch.selectedSegment, 0)] }

    func apply(font: NSFont, text: NSColor, background: NSColor, fill: NSColor) {
        self.font = font
        textColor = text
        self.background = background
        strip.fill = fill
        for button in [zoomOutButton, zoomInButton] { button.style(text: text) }
        costliest.apply(font: font, text: text)
        outline.apply(font: font, text: text, background: background)
        let size = graphView.graph.size
        graphView.apply(font: font, text: text, background: background)
        // Another font makes other boxes, which are to be fitted again.
        if graphView.graph.size != size { fittedSize = .zero }
        graphScroll.backgroundColor = background
        detailScroll.backgroundColor = background
        detailText.backgroundColor = background
        describe(graphView.selected)
        needsDisplay = true
        needsLayout = true
    }

    func show(_ plan: QueryPlan?, advice: [Int: PlanAdvice] = [:]) {
        opening?.cancel()
        opening = nil
        let graph = PlanGraph(plan ?? QueryPlan(steps: []), advice: advice)
        outline.show(plan, advice: advice)
        graphView.show(graph)
        costliest.show(graph)
        describe(nil)
        followsSize = true
        fittedSize = .zero
        needsLayout = true
    }

    /// Advice that came after the plan that shows, which is left as it is otherwise.
    func add(_ advice: [Int: PlanAdvice]) {
        guard !advice.isEmpty else { return }
        graphView.add(advice)
        outline.add(advice)
        // Also while the tree shows, for when the graph does again. What waits for a second click is described after that.
        guard let picked = graphView.selected, advice[picked] != nil, opening == nil else { return }
        describe(picked)
    }

    // MARK: Graph or tree

    @objc private func modeChosen() {
        defaults?.set(mode.rawValue, forKey: Self.modeKey)
        placeMode()
    }

    private func placeMode() {
        let isGraph = mode == .graph
        outline.scrollView.isHidden = isGraph
        graphScroll.isHidden = !isGraph
        for button in [zoomOutButton, zoomInButton, fitButton] { button.isHidden = !isGraph }
        detailScroll.isHidden = !isGraph || graphView.selected == nil || opening != nil
        strip.needsLayout = true
        needsLayout = true
    }

    /// Goes to a step, in the graph or the tree.
    func go(to id: Int) {
        guard mode == .graph else { return outline.select(id) }
        graphView.select(id)
        layoutSubtreeIfNeeded()
        graphView.scrollToNode(id)
        window?.makeFirstResponder(graphView)
    }

    // MARK: The step picked

    private func selected(_ id: Int?, mayClickAgain: Bool) {
        followsSize = false
        opening?.cancel()
        opening = nil
        // Where showing them moves the graph, a second click would miss the step.
        let staysPut = !detailScroll.isHidden && id.flatMap { graphView.graph.frames[$0] }.map(graphView.visibleRect.contains) == true
        guard mayClickAgain, !staysPut else { return showDetails(of: id) }
        opening = Task { [weak self] in
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            guard !Task.isCancelled else { return }
            self?.showDetails(of: id)
        }
    }

    private func showDetails(of id: Int?) {
        opening = nil
        describe(id)
        needsLayout = true
        layoutSubtreeIfNeeded()
        // What is said of it takes room from the graph.
        if let id, graphView.graph.frames[id].map(graphView.visibleRect.contains) != true { graphView.scrollToNode(id) }
    }

    private func describe(_ id: Int?) {
        detailScroll.isHidden = id == nil || mode != .graph
        needsDisplay = true
        needsLayout = true
        guard let id else { return detailText.string = "" }
        let node = graphView.graph.nodes[id]
        detailText.textStorage?.setAttributedString(
            PlanText.description(of: node, font: font, color: textColor))
        detailText.scroll(.zero)
    }

    private var pickedAdvice: PlanAdvice? { graphView.selected.flatMap { graphView.graph.nodes[$0].advice } }

    @objc private func copySQL() {
        guard let sql = pickedAdvice?.sql else { return }
        pasteboard.clearContents()
        pasteboard.setString(sql, forType: .string)
    }

    @objc private func openSQL() {
        if let sql = pickedAdvice?.sql { onOpenSQL?(sql) }
    }

    // MARK: Zoom

    @objc private func movedByHand() { followsSize = false }
    @objc private func zoomIn() { zoom(by: 1.25) }
    @objc private func zoomOut() { zoom(by: 0.8) }

    private func zoom(by factor: CGFloat) {
        followsSize = false
        let visible = graphScroll.contentView.bounds
        let zoom = min(max(graphScroll.magnification * factor, Self.zooms.lowerBound), Self.zooms.upperBound)
        graphScroll.setMagnification(zoom, centeredAt: NSPoint(x: visible.midX, y: visible.midY))
    }

    @objc private func fitChosen() {
        followsSize = true
        fit()
    }

    /// Makes the graph small enough to see whole, but not too small to read:
    /// of a larger one, the step that costs the most is shown.
    private func fit() {
        let room = graphScroll.frame.size, size = graphView.graph.size
        guard room.width > 0, room.height > 0, size.width > 0, size.height > 0 else { return }
        fittedSize = room
        let whole = min(room.width / size.width, room.height / size.height, 1)
        graphScroll.magnification = max(whole, Self.leastFit)
        let graph = graphView.graph
        guard whole < Self.leastFit, let worst = graph.costliest(1).first ?? graph.nodes.first?.id,
            let frame = graph.frames[graph.shown(worst)]
        else { return graphView.scroll(.zero) }
        let visible = graphScroll.contentView.bounds.size
        graphView.scroll(NSPoint(x: frame.midX - visible.width / 2, y: frame.midY - visible.height / 2))
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        // Its height goes by its width.
        strip.frame.size.width = bounds.width
        let top = strip.fittingSize.height
        strip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        let rest = NSRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
        outline.scrollView.frame = rest
        let detail = detailScroll.isHidden ? 0 : min(300, (bounds.width * 0.45).rounded())
        // A line between them.
        graphScroll.frame = NSRect(x: 0, y: top, width: max(rest.width - detail - (detail > 0 ? 1 : 0), 0), height: rest.height)
        let hasAdvice = detail > 0 && pickedAdvice != nil
        for button in [copyButton, openButton] { button.isHidden = !hasAdvice }
        let copySize = copyButton.fittingSize, openSize = openButton.fittingSize
        let actions = hasAdvice ? copySize.height + 16 : 0
        let left = bounds.width - detail
        detailScroll.frame = NSRect(x: left, y: top, width: detail, height: max(rest.height - actions, 0))
        copyButton.frame = NSRect(origin: NSPoint(x: left + 12, y: bounds.height - actions + 8), size: copySize)
        openButton.frame = NSRect(origin: NSPoint(x: copyButton.frame.maxX + 8, y: copyButton.frame.minY), size: openSize)
        if followsSize, graphScroll.frame.size != fittedSize { fit() }
    }

    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        bounds.fill()
        guard !detailScroll.isHidden else { return }
        NSColor.separatorColor.setFill()
        NSRect(x: detailScroll.frame.minX - 1, y: detailScroll.frame.minY, width: 1, height: bounds.height - detailScroll.frame.minY).fill(using: .sourceOver)
    }
}

/// The steps of a plan that cost the most, each a button that goes to it.
@MainActor
final class PlanCostliest: NSView {
    var onPick: ((Int) -> Void)?
    private let label = NSTextField(labelWithString: "Costliest steps")
    private(set) var buttons: [NSButton] = []
    private var graph = PlanGraph()
    private var font = NSFont.systemFont(ofSize: 12)
    private var textColor = NSColor.textColor
    private static let gap: CGFloat = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize { NSSize(width: 0, height: 20) }

    func apply(font: NSFont, text: NSColor) {
        self.font = NSFont(descriptor: font.fontDescriptor, size: min(font.pointSize, 12)) ?? font
        textColor = text
        show(graph)
    }

    func show(_ graph: PlanGraph) {
        self.graph = graph
        buttons.forEach { $0.removeFromSuperview() }
        buttons = graph.costliest().map { id in
            let node = graph.nodes[id]
            let button = NSButton(title: "", target: self, action: #selector(picked))
            let title = NSMutableAttributedString(
                string: [node.step.name, node.step.table].compactMap { $0 }.joined(separator: " · ") + "  ",
                attributes: [.font: font, .foregroundColor: textColor])
            title.append(NSAttributedString(string: PlanText.share(node.share), attributes: [
                .font: GridHeaderCell.font(for: font), .foregroundColor: PlanHeat(node.share).color ?? textColor,
            ]))
            button.attributedTitle = title
            button.tag = id
            button.isBordered = false
            button.toolTip = "Go to this step"
            addSubview(button)
            return button
        }
        label.font = font
        label.textColor = textColor.withAlphaComponent(0.85)
        label.isHidden = buttons.isEmpty
        needsLayout = true
    }

    @objc private func picked(_ button: NSButton) { onPick?(button.tag) }

    /// Those that fit are shown: a part of a name would say little.
    override func layout() {
        super.layout()
        var x: CGFloat = Self.gap
        for view in [label] + buttons as [NSView] {
            let size = view.fittingSize
            view.frame = NSRect(x: x, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
            view.isHidden = buttons.isEmpty || x + size.width > bounds.width
            x += size.width + Self.gap * 2
        }
    }
}
