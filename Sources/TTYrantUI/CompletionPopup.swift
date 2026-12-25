import AppKit
import DatabaseDriver

/// The list of completions under the cursor. The editor keeps the keyboard
/// and passes on the keys that are for the list.
@MainActor
final class CompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let mostRows = 10
    private static let widths: ClosedRange<CGFloat> = 180...480
    private static let rowID = NSUserInterfaceItemIdentifier("row")

    private(set) var completion: SQLCompletion?
    /// A row was clicked.
    var onAccept: (() -> Void)?

    private let table = ClickThroughTable()
    private let scroll = NSScrollView()
    private let box = NSBox()
    private var panel: NSPanel?
    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var colors: SQLColors?

    var isOpen: Bool { completion != nil }
    /// Where it is on the screen, while it is open.
    var frame: NSRect? { isOpen ? panel?.frame : nil }
    var selected: SQLCompletion.Item? {
        guard let completion, completion.items.indices.contains(table.selectedRow) else { return nil }
        return completion.items[table.selectedRow]
    }

    override init() {
        super.init()
        table.addTableColumn(NSTableColumn(identifier: .init("item")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.refusesFirstResponder = true
        table.allowsEmptySelection = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.setAccessibilityLabel("Completions")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 6
        box.borderWidth = 1
        box.contentViewMargins = NSSize(width: 0, height: 4)
        box.contentView = scroll
    }

    /// Shows them by `anchor`, on the screen, where the name being typed
    /// starts: under it, or over it when there is no room.
    func show(
        _ completion: SQLCompletion, at anchor: NSRect, of parent: NSWindow, font: NSFont, background: NSColor, colors: SQLColors
    ) {
        self.completion = completion
        self.font = font
        self.colors = colors
        box.fillColor = background.blended(withFraction: 0.07, of: colors.text) ?? background
        box.borderColor = colors.text.withAlphaComponent(0.2)
        table.rowHeight = GridCell.lineHeight(for: font) + 6
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.scrollRowToVisible(0)

        let widest = completion.items.map { CompletionRow.width($0, font: font) }.max() ?? 0
        let size = NSSize(
            width: min(max(widest.rounded(.up), Self.widths.lowerBound), Self.widths.upperBound),
            height: CGFloat(min(completion.items.count, Self.mostRows)) * table.rowHeight + 10)
        table.tableColumns[0].width = size.width - 2
        let origin = origin(by: anchor, of: parent, size: size)
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.appearance = parent.effectiveAppearance
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
    }

    /// Goes along with the word when typing has scrolled it to `anchor`.
    func follow(_ anchor: NSRect, of parent: NSWindow) {
        guard isOpen, let panel else { return }
        let origin = origin(by: anchor, of: parent, size: panel.frame.size)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    private func origin(by anchor: NSRect, of parent: NSWindow, size: NSSize) -> NSPoint {
        var origin = NSPoint(x: anchor.minX - CompletionRow.textStart, y: anchor.minY - size.height - 2)
        if let screen = (parent.screen ?? .main)?.visibleFrame {
            if origin.y < screen.minY { origin.y = anchor.maxY + 2 }
            origin.x = max(min(origin.x, screen.maxX - size.width), screen.minX)
        }
        return origin
    }

    func close() {
        guard isOpen else { return }
        completion = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    /// Up or down, going round at the ends.
    func move(by step: Int) {
        guard let count = completion?.items.count, count > 0 else { return }
        let row = (table.selectedRow + step + count) % count
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func makePanel() -> NSPanel {
        let panel = UnfocusedPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = box
        return panel
    }

    @objc private func clicked() {
        guard table.clickedRow >= 0 else { return }
        onAccept?()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { completion?.items.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard let colors, let items = completion?.items, items.indices.contains(row) else { return nil }
        let view = tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? CompletionRow ?? CompletionRow()
        view.identifier = Self.rowID
        view.show(items[row], font: font, colors: colors)
        return view
    }
}

/// A panel that leaves the keyboard where it is.
final class UnfocusedPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ClickThroughTable: NSTableView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// One completion: its icon, its name, and what it is at the right.
private final class CompletionRow: NSTableRowView {
    private static let iconSize: CGFloat = 14
    private static let inset: CGFloat = 8
    private static let gap: CGFloat = 16
    static let textStart = inset + iconSize + 6

    private var item: SQLCompletion.Item?
    private var font = NSFont.systemFont(ofSize: 12)
    private var colors: SQLColors?

    override var isSelected: Bool { didSet { needsDisplay = true } }

    static func width(_ item: SQLCompletion.Item, font: NSFont) -> CGFloat {
        let text = { (text: String) in (text as NSString).size(withAttributes: [.font: font]).width }
        return textStart + text(item.title) + (item.detail.map { gap + text($0) } ?? 0) + inset + 4
    }

    func show(_ item: SQLCompletion.Item, font: NSFont, colors: SQLColors) {
        self.item = item
        self.font = font
        self.colors = colors
        setAccessibilityLabel([item.title, item.detail].compactMap { $0 }.joined(separator: ", "))
        needsDisplay = true
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isSelected, let colors else { return }
        colors.keyword.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 0), xRadius: 4, yRadius: 4).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let item, let colors else { return }
        var color = colors.text
        var icon: CatalogIcon.Style?
        switch item.kind {
        case .keyword: color = colors.keyword
        case .type: color = colors.typeName
        case .function: icon = CatalogIcon.style(CatalogNode(name: "", kind: "function"))
        case .object(let node): icon = CatalogIcon.style(node)
        case .folder: icon = .init(icon: .folderSolid, color: colors.keyword)
        case .file: icon = .init(icon: .document, color: colors.text.withAlphaComponent(0.55))
        case .program: icon = .init(icon: .terminalFilled, color: colors.text.withAlphaComponent(0.55))
        case .variable: icon = .init(icon: .circle, color: colors.number)
        case .argument: icon = .init(icon: .braces, color: colors.parameter)
        }
        if let icon {
            icon.icon.image(size: Self.iconSize, color: icon.color).draw(
                in: NSRect(x: Self.inset, y: ((bounds.height - Self.iconSize) / 2).rounded(), width: Self.iconSize, height: Self.iconSize),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let height = GridCell.lineHeight(for: font)
        let y = ((bounds.height - height) / 2).rounded()
        func draw(_ text: String, x: CGFloat, width: CGFloat, color: NSColor) {
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
                .draw(with: NSRect(x: x, y: y, width: max(width, 0), height: height),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        let end = bounds.width - Self.inset
        let title = min((item.title as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1, end - Self.textStart)
        draw(item.title, x: Self.textStart, width: title, color: color)
        guard let detail = item.detail else { return }
        let start = Self.textStart + title + Self.gap
        let width = (detail as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1
        guard end - start > 20 else { return }
        draw(detail, x: max(start, end - width), width: min(width, end - start), color: colors.text.withAlphaComponent(0.55))
    }
}
