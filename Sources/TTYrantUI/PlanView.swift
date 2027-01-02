import AppKit
import DatabaseDriver

/// One line of a plan as it is shown: a step, or something its server says
/// of the step above it. A class, as an outline keeps its items by identity.
final class PlanLine {
    enum Content: Equatable {
        case step(QueryPlan.Step)
        case detail(QueryPlan.Step.Detail)
    }

    let content: Content
    /// A step's details first, then the steps it takes its rows from.
    fileprivate(set) var lines: [PlanLine]
    /// What a step costs by itself as a part of its plan, 0 to 1; nil where
    /// the server gives no cost.
    let share: Double?

    init(_ content: Content, lines: [PlanLine] = [], share: Double? = nil) {
        self.content = content
        self.lines = lines
        self.share = share
    }

    /// The lines of a plan, outermost steps first.
    static func lines(of plan: QueryPlan, advice: [Int: PlanAdvice] = [:]) -> [PlanLine] {
        let graph = PlanGraph(plan, advice: advice)
        return graph.nodes.filter { $0.parent == nil }.map { line($0, in: graph) }
    }

    private static func line(_ node: PlanGraph.Node, in graph: PlanGraph) -> PlanLine {
        PlanLine(
            .step(node.step),
            lines: (node.advice.map { [PlanLine(.detail(PlanText.advice($0)))] } ?? [])
                + node.step.details.map { PlanLine(.detail($0)) } + node.children.map { line(graph.nodes[$0], in: graph) },
            share: node.share)
    }
}

/// What a plan's cells say.
enum PlanText {
    /// A server's estimate of rows, marked as one: `~1,200`.
    static func rows(_ count: Double?) -> String {
        guard let count, count.isFinite else { return "" }
        return "~" + count.rounded().formatted(.number.precision(.fractionLength(0)))
    }

    static func cost(_ cost: Double?) -> String {
        guard let cost, cost.isFinite else { return "" }
        return cost.formatted(.number.precision(.fractionLength(0...2)))
    }

    /// A part of a plan's cost: `71%`.
    static func share(_ share: Double?) -> String {
        guard let share, share.isFinite else { return "" }
        return share > 0 && share < 0.01 ? "<1%" : share.formatted(.percent.precision(.fractionLength(0)))
    }

    private static func times(_ step: QueryPlan.Step) -> String? {
        step.timesRun.map { $0.rounded().formatted(.number.precision(.fractionLength(0))) }
    }

    /// What the server says a step costs, which is not what it costs by itself.
    static func costHelp(_ step: QueryPlan.Step) -> String {
        let cost = cost(step.cost)
        guard !cost.isEmpty else { return "" }
        let whole = step.steps.isEmpty ? "The server's cost for this step is \(cost)" : "With the steps inside it, the server's cost is \(cost)"
        return whole + (times(step).map { " each time it runs, about \($0) times." } ?? ".")
    }

    /// The rows a step gives each time it runs. Not `rowCount` where the rows
    /// of all its runs are known: that can be for one row of a join only.
    static func rowsEachRun(_ step: QueryPlan.Step) -> Double? {
        step.totalRows.map { $0 / max(step.timesRun ?? 1, 1) } ?? step.rowCount
    }

    /// The rows a step gives, and how often it runs: `~1 row × 1,200 runs`.
    static func flow(_ step: QueryPlan.Step) -> String {
        let count = rows(rowsEachRun(step))
        let runs = times(step)
        guard !count.isEmpty else { return runs.map { "~\($0) runs" } ?? "" }
        return count + (count == "~1" ? " row" : " rows") + (runs.map { " × \($0) runs" } ?? "") + (step.isPerProcess ? " per process" : "")
    }

    /// What the tree says of a step that there is advice on.
    static func advice(_ advice: PlanAdvice) -> QueryPlan.Step.Detail {
        .init("Advice", [advice.reason, advice.sql].compactMap { $0 }.joined(separator: " "))
    }

    /// A step as VoiceOver says it.
    static func spoken(_ step: QueryPlan.Step, share: Double?, hasAdvice: Bool = false) -> String {
        let cost = self.share(share)
        return [step.name, place(of: step), cost.isEmpty ? "" : "\(cost) of the cost", flow(step), hasAdvice ? "has advice" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// All that is known of a step, for the side of the graph.
    @MainActor static func description(of node: PlanGraph.Node, font: NSFont, color: NSColor) -> NSAttributedString {
        let step = node.step
        let text = NSMutableAttributedString()
        let bold = GridHeaderCell.font(for: font)
        func add(_ string: String, _ font: NSFont, _ color: NSColor, space: CGFloat) {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = space
            // A condition can be one long word.
            style.lineBreakMode = .byWordWrapping
            text.append(NSAttributedString(string: string + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        func add(_ label: String, _ value: String) {
            guard !value.isEmpty else { return }
            if !label.isEmpty { add(label, font, color.withAlphaComponent(0.8), space: 1) }
            add(value, font, color, space: 8)
        }
        let perProcess = step.isPerProcess ? " per process" : ""
        if let advice = node.advice {
            add("Advice", bold, color, space: 4)
            add(advice.reason, font, color, space: advice.sql == nil ? 16 : 6)
            if let sql = advice.sql { add(sql, NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular), color, space: 16) }
        }
        add(step.name, bold, color, space: 8)
        add("Reads", fullPlace(of: step))
        add("Cost by itself", share(node.share))
        if node.stepsInside > 0 { add("With the steps inside it", share(node.branchShare)) }
        let count = rows(rowsEachRun(step))
        if !count.isEmpty { add("Rows", count + (step.timesRun != nil ? " each time it runs" : "") + perProcess) }
        add("Runs", times(step).map { "~" + $0 + perProcess } ?? "")
        if step.timesRun != nil, step.totalRows != nil { add("Rows in all", rows(step.totalRows) + perProcess) }
        add("Cost the server gives", cost(step.cost) + (step.cost != nil && step.timesRun != nil ? " each time it runs" : ""))
        for detail in step.details { add(detail.label, line(.init("", detail.value), limit: 4000)) }
        return text
    }

    /// The table a step reads and the index it reads it by.
    static func place(of step: QueryPlan.Step) -> String {
        [step.table, step.index].compactMap { $0 }.joined(separator: " · ")
    }

    /// The same with the table's schema, for a tooltip.
    static func fullPlace(of step: QueryPlan.Step) -> String {
        let table = step.table.map { table in step.schema.map { "\($0).\(table)" } ?? table }
        return [table, step.index].compactMap { $0 }.joined(separator: " · ")
    }

    /// On one line, as a row has no more, and no longer than a grid's cell:
    /// a condition can list thousands of values, and a line of them is slow
    /// to draw.
    static func detail(_ detail: QueryPlan.Step.Detail) -> String { line(detail, limit: 500) }

    /// More of it for a tooltip, but not all: that is as slow to lay out.
    static func detailHelp(_ detail: QueryPlan.Step.Detail) -> String { line(detail, limit: 4000) }

    private static func line(_ detail: QueryPlan.Step.Detail, limit: Int) -> String {
        // Cut first: what is cut off is not worth going through.
        let start = detail.value.prefix(limit + 1)
        let value = (start.count > limit ? start.prefix(limit) + "…" : start)
            .split(whereSeparator: \.isNewline).joined(separator: " ")
        return detail.label.isEmpty ? value : "\(detail.label): \(value)"
    }

    /// What goes under a plan. `unseen` is what the tab's own session has
    /// that the connection the plan was made on does not see.
    /// It is first, as the end can be cut off, and `unseenNote` has it in full.
    static func footer(_ plan: QueryPlan, unseen: String?) -> [QueryText.Part] {
        var parts = ["Estimated by the server, not run", "Costs compare within this plan only"]
        if plan.dependsOnValues { parts.append("Other values could get another plan") }
        let notice = unseen.map { "Does not see this tab's \($0.hasPrefix("in a transaction") ? "transaction" : "session")" }
        return (notice.map { [.init(kind: .notice, text: $0)] } ?? []) + parts.map { .init(text: $0) }
    }

    /// Why a plan may not be the tab's own, or why none could be made of
    /// what runs in the tab.
    static func unseenNote(_ unseen: String) -> String {
        "This tab \(unseen.hasPrefix("in ") ? "is " : "")\(unseen). Plans are made on a connection of their own, which does not see that."
    }
}

/// A plan as a tree of its steps, in place of the result grid.
@MainActor
final class PlanOutline: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let scrollView = NSScrollView()
    private let outline = NSOutlineView()
    private(set) var lines: [PlanLine] = []
    private var font = NSFont.systemFont(ofSize: 12)
    private var textColor = NSColor.textColor
    private var borderColor = NSColor.separatorColor

    private enum Column: String, CaseIterable {
        case step = "Step"
        case place = "On"
        case rows = "Rows"
        case cost = "Cost"

        var id: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
        var help: String? {
            switch self {
            case .step, .place: nil
            case .rows: "About how many rows the step gives each time it runs"
            case .cost:
                "What the step costs by itself, without the steps inside it, as a part of the whole plan"
            }
        }
    }

    override init() {
        super.init()
        outline.dataSource = self
        outline.delegate = self
        outline.style = .plain
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.allowsColumnReordering = false
        outline.allowsMultipleSelection = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.indentationPerLevel = 16
        outline.autoresizesOutlineColumn = false
        for column in Column.allCases {
            let item = NSTableColumn(identifier: column.id)
            item.headerCell = GridHeaderCell(textCell: column.rawValue)
            item.headerToolTip = column.help
            item.minWidth = 48
            outline.addTableColumn(item)
        }
        outline.outlineTableColumn = outline.tableColumns.first
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        self.font = font
        textColor = text
        borderColor = text.withAlphaComponent(0.08)
        outline.backgroundColor = background
        scrollView.backgroundColor = background
        outline.rowHeight = GridCell.rowHeight(for: font)
        let headerFont = GridHeaderCell.font(for: font)
        for column in outline.tableColumns {
            column.headerCell.font = headerFont
            (column.headerCell as? GridHeaderCell)?.textColor = text
        }
        show(lines)
    }

    /// Shows a plan with every step open, or nothing for nil.
    func show(_ plan: QueryPlan?, advice: [Int: PlanAdvice] = [:]) { show(plan.map { PlanLine.lines(of: $0, advice: advice) } ?? []) }

    /// Advice that came after the plan, each first under its step. What is picked and folded stays so.
    func add(_ advice: [Int: PlanAdvice]) {
        var place = 0
        func go(through lines: [PlanLine]) {
            for line in lines {
                guard case .step = line.content else { continue }
                let found = advice[place].map(PlanText.advice), wasEmpty = line.lines.isEmpty
                place += 1
                go(through: line.lines)
                guard let found else { continue }
                line.lines.insert(PlanLine(.detail(found)), at: 0)
                if wasEmpty {
                    outline.reloadItem(line)
                    outline.expandItem(line)
                } else {
                    outline.insertItems(at: [0], inParent: line)
                }
            }
        }
        go(through: lines)
    }

    private func show(_ lines: [PlanLine]) {
        self.lines = lines
        sizeColumns()
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        if outline.numberOfRows > 0 { outline.scrollRowToVisible(0) }
    }

    /// Picks a step by its place among the plan's steps, each before those inside it.
    func select(_ index: Int) {
        // All are open, or a row would not be the step's.
        outline.expandItem(nil, expandChildren: true)
        let steps = (0..<outline.numberOfRows).filter { row in
            if case .step = (outline.item(atRow: row) as? PlanLine)?.content { true } else { false }
        }
        guard steps.indices.contains(index) else { return }
        outline.selectRowIndexes([steps[index]], byExtendingSelection: false)
        outline.scrollRowToVisible(steps[index])
        outline.window?.makeFirstResponder(outline)
    }

    /// The columns after the first are as wide as what they say; the first
    /// has the rest.
    private func sizeColumns() {
        let width = { (text: String, font: NSFont) in (text as NSString).size(withAttributes: [.font: font]).width }
        let headerFont = GridHeaderCell.font(for: font)
        var widest: [Column: CGFloat] = [:]
        var stepWidth = width(Column.step.rawValue, headerFont)
        func measure(_ lines: [PlanLine], depth: CGFloat) {
            for line in lines {
                guard case .step(let step) = line.content else { continue }
                stepWidth = max(stepWidth, width(step.name, font) + (depth + 1) * outline.indentationPerLevel)
                widest[.place] = max(widest[.place] ?? 0, width(PlanText.place(of: step), font))
                widest[.rows] = max(widest[.rows] ?? 0, width(PlanText.rows(PlanText.rowsEachRun(step)), font))
                widest[.cost] = max(widest[.cost] ?? 0, width(PlanText.share(line.share), font) + PlanCostCell.barWidth + 8)
                measure(line.lines, depth: depth + 1)
            }
        }
        measure(lines, depth: 0)
        let padding = GridCell.padding.width * 2 + 2
        for column in Column.allCases {
            guard let item = outline.tableColumn(withIdentifier: column.id) else { continue }
            if column == .step {
                item.width = min(max(stepWidth + padding, 160), 420)
            } else {
                let content = max(widest[column] ?? 0, width(column.rawValue, headerFont))
                item.width = min((content + padding).rounded(.up), column == .place ? 360 : 200)
            }
        }
    }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? PlanLine)?.lines.count ?? lines.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? PlanLine)?.lines[index] ?? lines[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? PlanLine)?.lines.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let row = PlanRowView()
        row.border = borderColor
        if let line = item as? PlanLine, case .detail(let detail) = line.content {
            // Across every column: what a server says of a step can be long.
            let indent = CGFloat(outlineView.level(forItem: item) + 1) * outlineView.indentationPerLevel
            row.showDetail(
                PlanText.detail(detail), help: PlanText.detailHelp(detail), indent: indent, font: font,
                color: textColor.withAlphaComponent(0.6))
        }
        return row
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let line = item as? PlanLine, case .step(let step) = line.content,
            let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) })
        else { return nil }
        switch column {
        case .cost:
            let cell = PlanCostCell()
            cell.show(PlanText.share(line.share), help: PlanText.costHelp(step), share: line.share, font: font, color: textColor)
            return cell
        case .step, .place, .rows:
            let cell = GridCell()
            let text =
                switch column {
                case .step: step.name
                case .place: PlanText.place(of: step)
                default: PlanText.rows(PlanText.rowsEachRun(step))
                }
            cell.show(text, font: font, color: column == .step ? textColor : textColor.withAlphaComponent(0.8))
            cell.toolTip = column == .place ? PlanText.fullPlace(of: step) : column == .rows ? PlanText.flow(step) : text
            return cell
        }
    }
}

/// A row of a plan: a border under it, and for something said of a step,
/// that text across the columns.
final class PlanRowView: NSTableRowView {
    var border = NSColor.separatorColor
    private var detail: GridCell?
    private var indent: CGFloat = 0

    func showDetail(_ text: String, help: String, indent: CGFloat, font: NSFont, color: NSColor) {
        let cell = GridCell()
        cell.show(text, font: font, color: color)
        cell.toolTip = help
        addSubview(cell)
        detail = cell
        self.indent = indent
    }

    override func layout() {
        super.layout()
        detail?.frame = NSRect(x: indent, y: 0, width: max(bounds.width - indent, 0), height: bounds.height)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        border.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill()
    }
}

/// A step's cost: a bar for its part of the whole plan's, then the number.
final class PlanCostCell: NSView {
    static let barWidth: CGFloat = 48
    private var text = NSAttributedString()
    private var share: Double?
    private var color = NSColor.textColor
    private var lineHeight: CGFloat = 0

    override var isFlipped: Bool { true }

    func show(_ string: String, help: String, share: Double?, font: NSFont, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        text = NSAttributedString(
            string: string, attributes: [.font: font, .foregroundColor: color.withAlphaComponent(0.8), .paragraphStyle: style])
        self.share = share
        self.color = color
        lineHeight = GridCell.lineHeight(for: font)
        toolTip = help
        setAccessibilityLabel(string)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let padding = GridCell.padding
        if let share {
            let track = NSRect(x: padding.width, y: (bounds.midY - 3).rounded(), width: Self.barWidth, height: 6)
            color.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            var bar = track
            // The cheapest still shows as a step that costs something.
            bar.size.width = share > 0 ? max((track.width * share).rounded(), 2) : 0
            color.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
        }
        let left = padding.width + Self.barWidth + 8
        let rect = NSRect(x: left, y: padding.height, width: max(bounds.width - left - padding.width, 0), height: lineHeight)
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
}
