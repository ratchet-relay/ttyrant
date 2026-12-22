import AppKit
import DatabaseDriver
import SwiftUI

/// The columns of the designer's grid of foreign keys, in order.
enum ForeignKeyField: String, CaseIterable {
    case name = "Name"
    case columns = "Columns"
    case table = "Referenced Table"
    case referencedColumns = "Referenced Columns"
    case onDelete = "On Delete"
    case onUpdate = "On Update"

    fileprivate var width: CGFloat {
        switch self {
        case .name: 210
        case .columns, .referencedColumns: 180
        case .table: 200
        case .onDelete, .onUpdate: 120
        }
    }
}

struct ForeignKeyGridView: NSViewRepresentable {
    let model: TableDesignModel
    let design: TableDesign
    let selection: Set<TableDesign.ForeignKey.ID>
    let keyToEdit: TableDesign.ForeignKey.ID?
    let isLocked: Bool
    let font: NSFont
    let text: NSColor
    let background: NSColor

    func makeCoordinator() -> ForeignKeyGrid { ForeignKeyGrid(model: model) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.apply(font: font, text: text, background: background)
        context.coordinator.sync()
        if keyToEdit != nil {
            // Once the row is on screen, and this update is over.
            DispatchQueue.main.async { [grid = context.coordinator] in grid.editRequestedRow() }
        }
    }
}

/// A row for each foreign key. Its name is typed, as in the grid of columns;
/// the rest is picked from menus made when they open.
@MainActor
final class ForeignKeyGrid: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let scrollView = NSScrollView()
    let table = TableDesignTableView()
    private let model: TableDesignModel
    private var shownIDs: [TableDesign.ForeignKey.ID] = []
    private var isSyncing = false
    private var editing: (id: TableDesign.ForeignKey.ID, name: String)?
    private var font = NSFont.systemFont(ofSize: 13)
    private var textColor = NSColor.textColor
    private var fills = (row: NSColor.clear, stripe: NSColor.clear)

    init(model: TableDesignModel) {
        self.model = model
        super.init()
        for field in ForeignKeyField.allCases {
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
            editName(row)
        }
        table.onDelete = { [weak self] in self?.model.dropForeignKeys() }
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

    /// Shows the design as it is. The name being typed is left alone.
    func sync() {
        isSyncing = true
        defer { isSyncing = false }
        let ids = model.design.foreignKeys.map(\.id)
        if ids != shownIDs {
            shownIDs = ids
            table.reloadData()
        } else {
            table.enumerateAvailableRowViews { _, row in
                for column in ForeignKeyField.allCases.indices {
                    guard let cell = self.table.view(atColumn: column, row: row, makeIfNecessary: false) as? ForeignKeyCell
                    else { continue }
                    self.fill(cell, row: row)
                }
            }
        }
        let selected = IndexSet(ids.indices.filter { model.pickedForeignKeys.contains(ids[$0]) })
        if selected != table.selectedRowIndexes { table.selectRowIndexes(selected, byExtendingSelection: false) }
    }

    func editRequestedRow() {
        guard let id = model.foreignKeyToEdit else { return }
        model.foreignKeyToEdit = nil
        guard let row = model.design.foreignKeys.firstIndex(where: { $0.id == id }) else { return }
        sync()
        editName(row)
    }

    func editName(_ row: Int) {
        guard shownIDs.indices.contains(row) else { return }
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(0)
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ForeignKeyCell else { return }
        table.window?.makeFirstResponder(cell.textField)
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { shownIDs.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let field = ForeignKeyField(rawValue: column.identifier.rawValue) else { return nil }
        let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? ForeignKeyCell ?? makeCell(field)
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
        model.pickedForeignKeys = Set(
            table.selectedRowIndexes.compactMap { shownIDs.indices.contains($0) ? shownIDs[$0] : nil })
    }

    private func makeCell(_ field: ForeignKeyField) -> ForeignKeyCell {
        let cell = ForeignKeyCell(field)
        cell.textField?.delegate = self
        cell.onFocus = { [weak self, weak cell] in
            guard let self, let cell, let key = shownKey(of: cell) else { return }
            editing = (key.id, key.value.name)
            if model.pickedForeignKeys != [key.id] { model.pickedForeignKeys = [key.id] }
        }
        cell.menuToOpen = { [weak self, weak cell] in
            guard let self, let cell, let key = shownKey(of: cell) else { return nil }
            table.window?.makeFirstResponder(table)
            model.pickedForeignKeys = [key.id]
            return menu(for: cell.field, of: key.id)
        }
        return cell
    }

    private func shownKey(of cell: NSView) -> TableDesign.ForeignKey? {
        let row = table.row(for: cell)
        return model.design.foreignKeys.indices.contains(row) ? model.design.foreignKeys[row] : nil
    }

    private func fill(_ cell: ForeignKeyCell, row: Int) {
        guard model.design.foreignKeys.indices.contains(row) else { return }
        let key = model.design.foreignKeys[row]
        let isGone = model.design.isGone(key)
        cell.show(
            model.text(in: cell.field, of: key), font: font, color: textColor.withAlphaComponent(isGone ? 0.4 : 1),
            // One that goes only with its column can still be moved to another.
            isGone: isGone, isEnabled: !key.isDropped && !model.isHalfApplied)
    }

    // MARK: Picking

    func menu(for field: ForeignKeyField, of id: TableDesign.ForeignKey.ID) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var groups: [String: NSMenu] = [:]
        for choice in model.choices(in: field, of: id) {
            let item = ForeignKeyMenuItem(choice)
            guard let group = choice.group else {
                menu.addItem(item)
                continue
            }
            if groups[group] == nil {
                let inner = NSMenu()
                inner.autoenablesItems = false
                groups[group] = inner
                let holder = menu.addItem(withTitle: group, action: nil, keyEquivalent: "")
                holder.submenu = inner
            }
            groups[group]?.addItem(item)
            if choice.isPicked { groups[group]?.supermenu?.items.first { $0.submenu === groups[group] }?.state = .on }
        }
        func say(_ text: String) { menu.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false }
        if field == .table || field == .referencedColumns {
            // One that failed is tried again, for the next time the menu opens.
            let failure = model.tablesProblem
            model.loadTablesIfNeeded()
            if let failure {
                say("The tables could not be read: \(failure)")
            } else if model.isReadingTables {
                say("Reading the tables…")
            }
        }
        if menu.items.isEmpty { say(field == .referencedColumns ? "Pick a table first" : "The table has no columns yet") }
        return menu
    }

    // MARK: Typing

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let editing else { return }
        model.edit { $0[foreignKey: editing.id]?.name = field.stringValue }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.sync() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            // The name is all there is to type: on to that of the next key.
            let row = table.row(for: control) + (command == #selector(NSResponder.insertTab(_:)) ? 1 : -1)
            let keys = model.design.foreignKeys
            if keys.indices.contains(row), !keys[row].isDropped { editName(row) } else { table.window?.makeFirstResponder(table) }
        case #selector(NSResponder.insertNewline(_:)): table.window?.makeFirstResponder(table)
        case #selector(NSResponder.cancelOperation(_:)):
            if let editing {
                (control as? NSTextField)?.stringValue = editing.name
                model.edit { $0[foreignKey: editing.id]?.name = editing.name }
            }
            table.window?.makeFirstResponder(table)
        default: return false
        }
        return true
    }
}

final class ForeignKeyMenuItem: NSMenuItem {
    private let choice: TableDesignModel.ForeignKeyChoice

    init(_ choice: TableDesignModel.ForeignKeyChoice) {
        self.choice = choice
        super.init(title: choice.title, action: #selector(pick), keyEquivalent: "")
        target = self
        state = choice.isPicked ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @MainActor @objc func pick() { choice.pick() }
}

/// One cell of the grid of foreign keys: a name to type, or a button that
/// opens a menu.
final class ForeignKeyCell: NSTableCellView {
    let field: ForeignKeyField
    var onFocus: () -> Void = {}
    var menuToOpen: () -> NSMenu? = { nil }
    private(set) var button: NSButton?
    /// Kept while it is open: its items are their own targets.
    private var menuShown: NSMenu?

    /// Says when the keyboard comes to it.
    private final class Field: NSTextField {
        var onFocus: () -> Void = {}
        override func becomeFirstResponder() -> Bool {
            onFocus()
            return super.becomeFirstResponder()
        }
    }

    init(_ field: ForeignKeyField) {
        self.field = field
        super.init(frame: .zero)
        guard field != .name else {
            let text = Field(string: "")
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
        button.image = Icon.chevronDown.image(size: 12)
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
