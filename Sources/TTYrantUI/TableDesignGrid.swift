import AppKit
import DatabaseDriver
import SwiftUI

/// The columns of the designer's grid, in order.
enum TableDesignField: String, CaseIterable {
    case name = "Name"
    case type = "Type"
    case length = "Length"
    case decimals = "Decimals"
    case notNull = "Not Null"
    case key = "Key"
    case defaultValue = "Default"
    case comment = "Comment"

    fileprivate var width: CGFloat {
        switch self {
        case .name: 190
        case .type: 205
        case .length: 70
        case .decimals: 80
        case .notNull: 76
        case .key: 56
        case .defaultValue: 170
        case .comment: 240
        }
    }
}

struct TableDesignGridView: NSViewRepresentable {
    let model: TableDesignModel
    let design: TableDesign
    let selection: Set<TableDesign.Row.ID>
    let rowToEdit: TableDesign.Row.ID?
    let isLocked: Bool
    let font: NSFont
    let text: NSColor
    let background: NSColor

    func makeCoordinator() -> TableDesignGrid { TableDesignGrid(model: model) }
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

/// A row for each column of the table, edited in place: what is typed is
/// taken letter by letter, and Escape puts back what was there.
@MainActor
final class TableDesignGrid: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let scrollView = NSScrollView()
    let table = TableDesignTableView()
    private let model: TableDesignModel
    private var shownIDs: [TableDesign.Row.ID] = []
    private var isSyncing = false
    private var editing: (id: TableDesign.Row.ID, start: TableDescription.Column)?
    /// What the user typed of a type, without what was completed.
    private var typed = ""
    /// The change under way takes text away.
    private var isDeleting = false
    private var font = NSFont.systemFont(ofSize: 13)
    private var textColor = NSColor.textColor
    private var fills = (row: NSColor.clear, stripe: NSColor.clear)

    init(model: TableDesignModel) {
        self.model = model
        super.init()
        for field in TableDesignField.allCases {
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
            edit(row, .name)
        }
        table.onDelete = { [weak self] in self?.model.dropSelection() }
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

    /// Shows the design as it is. The cell being typed in is left alone.
    func sync() {
        isSyncing = true
        defer { isSyncing = false }
        let ids = model.design.rows.map(\.id)
        if ids != shownIDs {
            shownIDs = ids
            table.reloadData()
        } else {
            table.enumerateAvailableRowViews { _, row in
                for column in TableDesignField.allCases.indices {
                    guard let cell = self.table.view(atColumn: column, row: row, makeIfNecessary: false) as? TableDesignCell
                    else { continue }
                    self.fill(cell, row: row)
                }
            }
        }
        let selected = IndexSet(ids.indices.filter { model.selection.contains(ids[$0]) })
        if selected != table.selectedRowIndexes { table.selectRowIndexes(selected, byExtendingSelection: false) }
    }

    func editRequestedRow() {
        guard let id = model.rowToEdit else { return }
        model.rowToEdit = nil
        guard let row = model.design.rows.firstIndex(where: { $0.id == id }) else { return }
        sync()
        edit(row, .name)
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { shownIDs.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let field = TableDesignField(rawValue: column.identifier.rawValue) else { return nil }
        let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? TableDesignCell ?? makeCell(field)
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
        model.selection = Set(table.selectedRowIndexes.compactMap { shownIDs.indices.contains($0) ? shownIDs[$0] : nil })
    }

    private func makeCell(_ field: TableDesignField) -> TableDesignCell {
        let cell = TableDesignCell(field, types: model.capabilities.columnTypes)
        cell.textField?.delegate = self
        cell.onFocus = { [weak self, weak cell] in
            guard let self, let cell else { return }
            began(cell)
        }
        cell.onToggle = { [weak self, weak cell] isOn in
            guard let self, let cell, let row = shownRow(of: cell) else { return }
            model.edit {
                if cell.field == .key { $0.setInKey(row.id, isOn) } else { $0[row.id]?.isNullable = !isOn }
            }
        }
        cell.onPick = { [weak self, weak cell] type in
            guard let self, let cell, let row = shownRow(of: cell) else { return }
            table.window?.makeFirstResponder(table)
            model.type(type, in: .type, of: row.id, from: row.column)
        }
        return cell
    }

    private func shownRow(of cell: NSView) -> TableDesign.Row? {
        let row = table.row(for: cell)
        return model.design.rows.indices.contains(row) ? model.design.rows[row] : nil
    }

    private func fill(_ cell: TableDesignCell, row place: Int) {
        guard model.design.rows.indices.contains(place) else { return }
        let row = model.design.rows[place]
        let color = textColor.withAlphaComponent(row.isDropped ? 0.4 : 1)
        switch cell.field {
        case .notNull:
            let isNeverNull = model.isNeverNull(row)
            cell.show(isOn: isNeverNull || !row.column.isNullable, isEnabled: !isNeverNull && !row.isDropped && !model.isHalfApplied)
        case .key:
            cell.show(
                keyPlace: model.design.key.firstIndex(of: row.id).map { $0 + 1 }, font: font, color: textColor,
                isEnabled: !row.isDropped && !model.isHalfApplied)
        default:
            cell.show(
                model.text(in: cell.field, of: row.column), font: font, color: color, isDropped: row.isDropped,
                isEditable: model.canType(in: cell.field, of: row))
        }
    }

    // MARK: Typing

    private func began(_ cell: TableDesignCell) {
        guard let row = shownRow(of: cell) else { return }
        editing = (row.id, row.column)
        typed = cell.textField?.stringValue ?? ""
        if model.selection != [row.id] { model.selection = [row.id] }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let cell = field.superview as? TableDesignCell, let editing
        else { return }
        var text = field.stringValue
        if cell.field == .type, let editor = field.currentEditor() as? NSTextView {
            // Not after a letter is taken away, or it would come right back.
            let wasDeleting = isDeleting
            isDeleting = false
            typed = text
            let isAtEnd = editor.selectedRange() == NSRange(location: (text as NSString).length, length: 0)
            if !wasDeleting, isAtEnd, !editor.hasMarkedText(), let name = model.capabilities.typeNames(startingWith: text).first {
                text = complete(name, in: editor)
            }
        }
        model.type(text, in: cell.field, of: editing.id, from: editing.start)
    }

    /// Puts the rest of a type's name after what is typed, selected: the next
    /// letter replaces it, and leaving the cell takes it.
    private func complete(_ name: String, in editor: NSTextView) -> String {
        let start = (typed as NSString).length
        let text = typed + (name as NSString).substring(from: start)
        editor.string = text
        editor.setSelectedRange(NSRange(location: start, length: (text as NSString).length - start))
        return text
    }

    /// Another type that starts with what is typed. False when there is none.
    private func completeNext(_ editor: NSTextView, by step: Int) -> Bool {
        guard let editing else { return false }
        let names = model.capabilities.typeNames(startingWith: typed)
        guard names.count > 1 else { return false }
        let shown = names.firstIndex { $0.lowercased() == editor.string.lowercased() }
        let next = shown.map { ($0 + step + names.count) % names.count } ?? 0
        let text = complete(names[next], in: editor)
        model.type(text, in: .type, of: editing.id, from: editing.start)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // A type typed in full comes apart into its cells; a number that is none goes.
        DispatchQueue.main.async { [weak self] in self?.sync() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard let cell = control.superview as? TableDesignCell else { return false }
        isDeleting = NSStringFromSelector(command).hasPrefix("delete")
        switch command {
        case #selector(NSResponder.insertTab(_:)): move(from: cell, by: 1)
        case #selector(NSResponder.insertBacktab(_:)): move(from: cell, by: -1)
        case #selector(NSResponder.moveDown(_:)): return cell.field == .type && completeNext(textView, by: 1)
        case #selector(NSResponder.moveUp(_:)): return cell.field == .type && completeNext(textView, by: -1)
        case #selector(NSResponder.insertNewline(_:)): table.window?.makeFirstResponder(table)
        case #selector(NSResponder.cancelOperation(_:)):
            if let editing {
                let start = model.text(in: cell.field, of: editing.start)
                (control as? NSTextField)?.stringValue = start
                model.edit { $0[editing.id] = editing.start }
            }
            table.window?.makeFirstResponder(table)
        default: return false
        }
        return true
    }

    /// To the next cell that can be typed in, on the next row if need be.
    private func move(from cell: TableDesignCell, by step: Int) {
        let fields = TableDesignField.allCases
        guard let column = fields.firstIndex(of: cell.field) else { return }
        var place = table.row(for: cell) * fields.count + column + step
        while place >= 0, place < shownIDs.count * fields.count {
            let (row, field) = (place / fields.count, fields[place % fields.count])
            if model.design.rows.indices.contains(row), model.canType(in: field, of: model.design.rows[row]) {
                return edit(row, field)
            }
            place += step
        }
        table.window?.makeFirstResponder(table)
    }

    func edit(_ row: Int, _ field: TableDesignField) {
        guard shownIDs.indices.contains(row), let column = TableDesignField.allCases.firstIndex(of: field) else { return }
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(column)
        guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? TableDesignCell,
            let text = cell.textField
        else { return }
        // The type before it may have changed what this cell takes.
        fill(cell, row: row)
        table.window?.makeFirstResponder(text)
    }
}

/// Return edits the selected row, and Delete drops it.
final class TableDesignTableView: NSTableView {
    var onEdit: () -> Void = {}
    var onDelete: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onEdit()
        case 51, 117: onDelete()
        default: super.keyDown(with: event)
        }
    }

    /// A click on text goes straight into it, without a first one to select
    /// the row; with a modifier, it selects rows.
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        if let event, event.type == .leftMouseDown, responder is NSTextField {
            return event.modifierFlags.isDisjoint(with: [.command, .shift])
                && (responder as? NSTextField)?.isEditable == true
        }
        return super.validateProposedFirstResponder(responder, for: event)
    }
}

/// One cell of the designer's grid: text, a check box or a key.
final class TableDesignCell: NSTableCellView {
    let field: TableDesignField
    var onFocus: () -> Void = {}
    var onToggle: (Bool) -> Void = { _ in }
    var onPick: (String) -> Void = { _ in }
    private(set) var button: NSButton?
    private let types: [String]

    /// Says when the keyboard comes to it.
    private final class Field: NSTextField {
        var onFocus: () -> Void = {}
        override func becomeFirstResponder() -> Bool {
            onFocus()
            return super.becomeFirstResponder()
        }
    }

    init(_ field: TableDesignField, types: [String]) {
        self.field = field
        self.types = types
        super.init(frame: .zero)
        switch field {
        case .notNull:
            let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled))
            box.setAccessibilityLabel(field.rawValue)
            add(box)
        case .key:
            let key = NSButton(title: "", target: self, action: #selector(toggled))
            key.setButtonType(.pushOnPushOff)
            key.isBordered = false
            key.imagePosition = .imageLeading
            key.imageHugsTitle = true
            (key.cell as? NSButtonCell)?.highlightsBy = []
            (key.cell as? NSButtonCell)?.showsStateBy = []
            key.setAccessibilityLabel("Primary key")
            add(key)
        default:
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
            if field == .type {
                let arrow = NSButton(image: Icon.chevronDown.image(size: 12), target: self, action: #selector(showTypes))
                arrow.isBordered = false
                arrow.setAccessibilityLabel("Types")
                add(arrow)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func add(_ button: NSButton) {
        self.button = button
        addSubview(button)
    }

    override func layout() {
        super.layout()
        let arrow: CGFloat = field == .type ? 20 : 0
        if let textField {
            let height = GridCell.lineHeight(for: textField.font ?? .systemFont(ofSize: 13)) + 2
            // The text field insets its text by 2 of its own.
            textField.frame = NSRect(
                x: 4, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - 8 - arrow, 0), height: height)
            button?.frame = NSRect(x: bounds.maxX - arrow - 2, y: 0, width: arrow, height: bounds.height)
        } else if let button {
            let size = field == .key ? bounds.size : button.fittingSize
            button.frame = NSRect(
                x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width, height: size.height)
        }
    }

    func show(_ string: String, font: NSFont, color: NSColor, isDropped: Bool, isEditable: Bool) {
        guard let textField else { return }
        textField.isEditable = isEditable
        button?.isEnabled = isEditable
        button?.contentTintColor = color
        // Not while it is typed in.
        guard textField.currentEditor() == nil else { return }
        textField.font = font
        textField.textColor = color
        if isDropped {
            textField.attributedStringValue = NSAttributedString(
                string: string,
                attributes: [.font: font, .foregroundColor: color, .strikethroughStyle: NSUnderlineStyle.single.rawValue])
        } else {
            textField.stringValue = string
        }
        toolTip = string.isEmpty ? nil : string
    }

    func show(isOn: Bool, isEnabled: Bool) {
        button?.state = isOn ? .on : .off
        button?.isEnabled = isEnabled
    }

    /// Its place in the primary key, counted from 1; nil when it is not in it.
    func show(keyPlace place: Int?, font: NSFont, color: NSColor, isEnabled: Bool) {
        button?.state = place == nil ? .off : .on
        button?.isEnabled = isEnabled
        button?.image = place == nil ? nil : Icon.key.image(size: 14, color: .systemOrange)
        button?.attributedTitle = NSAttributedString(
            string: place.map(String.init) ?? "", attributes: [.font: font, .foregroundColor: color])
        toolTip = place == nil ? "Click to put it in the primary key" : "Click to take it out of the primary key"
    }

    @objc private func toggled() { onToggle(button?.state == .on) }

    @objc private func showTypes() {
        let menu = NSMenu()
        for type in types {
            let item = menu.addItem(withTitle: type, action: #selector(picked), keyEquivalent: "")
            item.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY : 0), in: self)
    }

    @objc private func picked(_ item: NSMenuItem) { onPick(item.title) }
}
