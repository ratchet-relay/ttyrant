import AppKit
import DatabaseDriver
import SwiftUI

/// A column of a page of the designer that lists what a table has, such as
/// its foreign keys. The raw value is its heading.
protocol DesignListField: RawRepresentable<String>, CaseIterable, Equatable, Sendable {
    var width: CGFloat { get }
    /// Whether it is typed in; otherwise it is picked from a menu.
    var isTyped: Bool { get }
}

struct DesignListRow {
    var id: Int
    var isDropped: Bool
    /// Dropped, or going along with something that is.
    var isGone: Bool
}

/// What such a page shows, and what is done to it there.
@MainActor
protocol DesignList {
    associatedtype Field: DesignListField

    /// The columns to show: all of them, unless the database has no use for some.
    var fields: [Field] { get }
    var rows: [DesignListRow] { get }
    var isLocked: Bool { get }
    var picked: Set<Int> { get nonmutating set }
    /// The row the grid is to put the keyboard in.
    var rowToEdit: Int? { get nonmutating set }
    func text(in field: Field, of id: Int) -> String
    /// Whether a row that is not dropped has something to say there.
    func has(_ field: Field, _ id: Int) -> Bool
    func type(_ text: String, in field: Field, of id: Int)
    func menu(for field: Field, of id: Int) -> NSMenu
    func drop()
}

extension DesignList {
    var fields: [Field] { Array(Field.allCases) }
}

/// Something to pick in a cell. Picking a column that is in takes it out.
struct DesignChoice {
    var title: String
    var isPicked: Bool
    /// The schema whose menu it is in, when not the table's own.
    var group: String?
    var pick: @MainActor () -> Void
}

/// The grid of a list. What it is given besides the list is there for SwiftUI
/// to see that something changed.
struct DesignListView<List: DesignList>: NSViewRepresentable {
    let list: List
    let design: TableDesign
    let selection: Set<Int>
    let rowToEdit: Int?
    let isLocked: Bool
    let font: NSFont
    let text: NSColor
    let background: NSColor

    func makeCoordinator() -> DesignListGrid<List> { DesignListGrid(list) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.apply(font: font, text: text, background: background)
        context.coordinator.sync()
        if rowToEdit != nil {
            // Once the row is on screen, and this update is over.
            DispatchQueue.main.async { [grid = context.coordinator] in grid.editRequestedRow() }
        }
    }
}

/// A row for each thing in a list. Menus are made when they open.
@MainActor
final class DesignListGrid<List: DesignList>: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    typealias Field = List.Field

    let scrollView = NSScrollView()
    let table = TableDesignTableView()
    private let list: List
    private let fields: [Field]
    private var shownIDs: [Int] = []
    private var isSyncing = false
    private var editing: (id: Int, field: Field, text: String)?
    private var font = NSFont.systemFont(ofSize: 13)
    private var textColor = NSColor.textColor
    private var fills = (row: NSColor.clear, stripe: NSColor.clear)

    init(_ list: List) {
        self.list = list
        fields = list.fields
        super.init()
        for field in fields {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(field.rawValue))
            column.headerCell = GridHeaderCell(textCell: field.rawValue)
            column.width = field.width
            column.minWidth = 40
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = []
        table.intercellSpacing = .zero
        table.style = .plain
        table.onEdit = { [weak self] in
            guard let self, let row = table.selectedRowIndexes.first else { return }
            edit(row)
        }
        table.onDelete = { [weak self] in self?.list.drop() }
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        guard font != self.font || text != textColor || background != table.backgroundColor else { return }
        self.font = font
        textColor = text
        table.backgroundColor = background
        scrollView.backgroundColor = background
        fills = (background, background.blended(withFraction: 0.04, of: text) ?? background)
        table.rowHeight = GridCell.lineHeight(for: font) + 10
        for column in table.tableColumns {
            (column.headerCell as? GridHeaderCell)?.font = GridHeaderCell.font(for: font)
            (column.headerCell as? GridHeaderCell)?.textColor = text
        }
        table.headerView?.needsDisplay = true
        shownIDs = []
    }

    /// Shows the design as it is. What is being typed is left alone.
    func sync() {
        isSyncing = true
        defer { isSyncing = false }
        let ids = list.rows.map(\.id)
        if ids != shownIDs {
            shownIDs = ids
            table.reloadData()
        } else {
            table.enumerateAvailableRowViews { _, row in
                for column in self.fields.indices {
                    guard let cell = self.table.view(atColumn: column, row: row, makeIfNecessary: false) as? DesignListCell<Field>
                    else { continue }
                    self.fill(cell, row: row)
                }
            }
        }
        let selected = IndexSet(ids.indices.filter { list.picked.contains(ids[$0]) })
        if selected != table.selectedRowIndexes { table.selectRowIndexes(selected, byExtendingSelection: false) }
    }

    func editRequestedRow() {
        guard let id = list.rowToEdit else { return }
        list.rowToEdit = nil
        guard let row = list.rows.firstIndex(where: { $0.id == id }) else { return }
        sync()
        edit(row)
    }

    /// Puts the keyboard in a cell that is typed in: the first of the row,
    /// unless told which.
    func edit(_ row: Int, _ field: Field? = nil) {
        guard shownIDs.indices.contains(row),
            let column = fields.firstIndex(where: { field == nil ? $0.isTyped : $0 == field })
        else { return }
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(column)
        guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? DesignListCell<Field> else { return }
        table.window?.makeFirstResponder(cell.textField)
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { shownIDs.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let field = Field(rawValue: column.identifier.rawValue) else { return nil }
        let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? DesignListCell<Field> ?? makeCell(field)
        cell.identifier = column.identifier
        fill(cell, row: row)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = GridRowView()
        view.fill = row % 2 == 1 ? fills.stripe : fills.row
        view.border = .clear
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing else { return }
        list.picked = Set(
            table.selectedRowIndexes.compactMap { shownIDs.indices.contains($0) ? shownIDs[$0] : nil })
    }

    private func makeCell(_ field: Field) -> DesignListCell<Field> {
        let cell = DesignListCell(field)
        cell.textField?.delegate = self
        cell.onFocus = { [weak self, weak cell] in
            guard let self, let cell, let id = shownRow(of: cell)?.id else { return }
            editing = (id, cell.field, list.text(in: cell.field, of: id))
            if list.picked != [id] { list.picked = [id] }
        }
        cell.menuToOpen = { [weak self, weak cell] in
            guard let self, let cell, let id = shownRow(of: cell)?.id else { return nil }
            table.window?.makeFirstResponder(table)
            list.picked = [id]
            return list.menu(for: cell.field, of: id)
        }
        return cell
    }

    private func shownRow(of cell: NSView) -> DesignListRow? {
        let (row, rows) = (table.row(for: cell), list.rows)
        return rows.indices.contains(row) ? rows[row] : nil
    }

    private func canEdit(_ field: Field, _ row: DesignListRow) -> Bool {
        // One that goes only with a column can still be moved to another.
        !row.isDropped && !list.isLocked && list.has(field, row.id)
    }

    private func fill(_ cell: DesignListCell<Field>, row: Int) {
        let rows = list.rows
        guard rows.indices.contains(row) else { return }
        let shown = rows[row]
        cell.show(
            list.text(in: cell.field, of: shown.id), font: font, color: textColor.withAlphaComponent(shown.isGone ? 0.4 : 1),
            isGone: shown.isGone, isEnabled: canEdit(cell.field, shown))
    }

    // MARK: Typing

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let editing else { return }
        list.type(field.stringValue, in: editing.field, of: editing.id)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.sync() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertTab(_:)): move(from: control, by: 1)
        case #selector(NSResponder.insertBacktab(_:)): move(from: control, by: -1)
        case #selector(NSResponder.insertNewline(_:)): table.window?.makeFirstResponder(table)
        case #selector(NSResponder.cancelOperation(_:)):
            if let editing {
                (control as? NSTextField)?.stringValue = editing.text
                list.type(editing.text, in: editing.field, of: editing.id)
            }
            table.window?.makeFirstResponder(table)
        default: return false
        }
        return true
    }

    /// On to the next cell that is typed in, in this row or another.
    private func move(from control: NSView, by step: Int) {
        let rows = list.rows
        var place = table.row(for: control) * fields.count + table.column(for: control) + step
        while place >= 0, place < rows.count * fields.count {
            let (row, field) = (place / fields.count, fields[place % fields.count])
            if field.isTyped, canEdit(field, rows[row]) { return edit(row, field) }
            place += step
        }
        table.window?.makeFirstResponder(table)
    }
}

final class DesignMenuItem: NSMenuItem {
    private let choice: DesignChoice

    init(_ choice: DesignChoice) {
        self.choice = choice
        super.init(title: choice.title, action: #selector(pick), keyEquivalent: "")
        target = self
        state = choice.isPicked ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @MainActor @objc func pick() { choice.pick() }
}

extension NSMenu {
    /// The choices of a cell, those of another schema in a menu of their own.
    convenience init(_ choices: [DesignChoice]) {
        self.init()
        autoenablesItems = false
        var groups: [String: NSMenu] = [:]
        for choice in choices {
            let item = DesignMenuItem(choice)
            guard let group = choice.group else {
                addItem(item)
                continue
            }
            if groups[group] == nil {
                let inner = NSMenu()
                inner.autoenablesItems = false
                groups[group] = inner
                addItem(withTitle: group, action: nil, keyEquivalent: "").submenu = inner
            }
            groups[group]?.addItem(item)
            if choice.isPicked { items.first { $0.submenu === groups[group] }?.state = .on }
        }
    }

    /// A line that cannot be picked.
    func say(_ text: String) { addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false }
}

/// One cell of the grid: text to type, or a button that opens a menu.
final class DesignListCell<Field: DesignListField>: NSTableCellView {
    let field: Field
    var onFocus: () -> Void = {}
    var menuToOpen: () -> NSMenu? = { nil }
    private(set) var button: NSButton?
    /// Kept while it is open: its items are their own targets.
    private var menuShown: NSMenu?

    init(_ field: Field) {
        self.field = field
        super.init(frame: .zero)
        guard !field.isTyped else {
            let text = DesignTextField(string: "")
            text.isBordered = false
            text.drawsBackground = false
            text.focusRingType = .none
            text.lineBreakMode = .byTruncatingTail
            text.cell?.isScrollable = true
            text.isAutomaticTextCompletionEnabled = false
            text.onFocus = { [weak self] in self?.onFocus() }
            text.setAccessibilityLabel(field.rawValue)
            addSubview(text)
            textField = text
            return
        }
        let button = NSButton(title: "", target: self, action: #selector(open))
        button.isBordered = false
        button.alignment = .left
        button.imagePosition = .imageTrailing
        button.lineBreakMode = .byTruncatingTail
        button.setAccessibilityLabel(field.rawValue)
        addSubview(button)
        self.button = button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        if let textField {
            let height = GridCell.lineHeight(for: textField.font ?? .systemFont(ofSize: 13)) + 2
            // The text field insets its text by 2 of its own.
            textField.frame = NSRect(
                x: 4, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - 8, 0), height: height)
        }
        button?.frame = bounds.insetBy(dx: 6, dy: 0)
    }

    func show(_ string: String, font: NSFont, color: NSColor, isGone: Bool, isEnabled: Bool) {
        toolTip = string.isEmpty ? nil : string
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if isGone { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let button {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            attributes[.paragraphStyle] = style
            button.isEnabled = isEnabled
            button.image = isEnabled ? Icon.chevronDown.image(size: 12) : nil
            button.contentTintColor = color
            button.attributedTitle = NSAttributedString(string: string, attributes: attributes)
            button.setAccessibilityValue(string)
        }
        guard let textField else { return }
        textField.isEditable = isEnabled
        // Not while it is typed in.
        guard textField.currentEditor() == nil else { return }
        textField.font = font
        textField.textColor = color
        if isGone {
            textField.attributedStringValue = NSAttributedString(string: string, attributes: attributes)
        } else {
            textField.stringValue = string
        }
    }

    @objc private func open() {
        menuShown = menuToOpen()
        menuShown?.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY : 0), in: self)
    }
}

/// Says when the keyboard comes to it.
private final class DesignTextField: NSTextField {
    var onFocus: () -> Void = {}
    override func becomeFirstResponder() -> Bool {
        onFocus()
        return super.becomeFirstResponder()
    }
}
