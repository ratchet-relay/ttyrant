import AppKit
import DatabaseDriver
import Observation
import TTYrantKit

/// Whose tables a list is of.
struct TableListPlace: Equatable {
    var connection: String
    /// Nil for a driver without databases to choose from.
    var database: String?
    /// Nil for a driver without schemas.
    var schema: String?
}

/// A tab with every table of a schema, one to a row, with what the driver says
/// of each to sort and compare by. It holds no connection: each time it is
/// read, it is on one of its own that only looks.
@MainActor
final class TableListPane: NSObject, Pane {
    static let kind = "tables"

    /// What the rows are in the order of: a column by its name, as they are
    /// not known before the list is read, or the tables' names for nil.
    struct Order: Equatable {
        var column: String?
        var isAscending = true
    }

    /// What a table's menu does in its own way here.
    struct RowActions {
        var open: @MainActor () -> Void
        var rename: @MainActor () -> Void
        var refresh: @MainActor () -> Void
    }

    let place: TableListPlace
    private(set) var order: Order
    private(set) var list: TableList?
    /// The tables in the order they are shown.
    private(set) var rows: [TableList.Row] = []
    /// What the bar says: how many there are, or what is wrong.
    var message: String { label.stringValue }

    /// The menu of a table, as the Connections panel has it.
    var menu: (CatalogObject, RowActions) -> [[ConnectionsMenuItem]] = { _, _ in [] }
    var onOpenTable: (CatalogObject) -> Void = { _ in }
    /// False when it kept its name, once the user has been told why.
    var onRename: (CatalogObject, String) async -> Bool = { _, _ in false }

    private weak var store: ConnectionStore?
    private var reading: Task<Void, Never>?
    /// The store's, of the database as it was last heard of.
    private var revision = 0
    /// It has to be read before it is next looked at.
    private var isStale = true
    /// The table whose name is being changed, in a field over its cell.
    private(set) var renaming: (table: CatalogObject, field: NSTextField)?
    /// Read, or renamed in, while a name was being changed, to be shown after.
    private var held: TableList?

    let table = TableListView()
    private let scroll = NSScrollView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let refreshButton = ToolbarButton(icon: .refresh, help: "Refresh")
    private let padded = PaddedView()
    private var bar: ToolbarStrip!
    private var stack: StackedView!
    private var font = NSFont.systemFont(ofSize: 12)
    private var textColor = NSColor.textColor
    private var rowColor = NSColor.clear
    private var stripeColor = NSColor.clear
    private var borderColor = NSColor.separatorColor
    private static let cellID = NSUserInterfaceItemIdentifier("cell")
    private static let rowID = NSUserInterfaceItemIdentifier("row")

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(place: TableListPlace, order: Order = Order(), connections: ConnectionStore?, appearance: Appearance) {
        self.place = place
        self.order = order
        store = connections
        super.init()
        build()
        apply(appearance)
        watch()
    }

    /// A tab as it was saved. The tables are not: it reads them again.
    convenience init?(settings: [String: String], connections: ConnectionStore?, appearance: Appearance) {
        guard let connection = settings["connection"] else { return nil }
        self.init(
            place: TableListPlace(connection: connection, database: settings["database"], schema: settings["schema"]),
            order: Order(column: settings["order"], isAscending: settings["descending"] == nil),
            connections: connections, appearance: appearance)
    }

    /// Whether it is on a saved connection, and in that database of it when
    /// one is given.
    func isOn(_ connection: String, database: String?) -> Bool {
        place.connection == connection
            && (database == nil || (place.database ?? store?.ownDatabase(of: connection)) == database)
    }

    /// Whether a name is being typed. Taking the keyboard from its field would
    /// send it to the server as it is.
    var isTypingName: Bool { renaming?.field.currentEditor() != nil }

    // MARK: Pane

    var view: NSView { padded }
    var keyView: NSView { table }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    var title: String {
        let name = place.schema ?? place.database ?? store?.saved.connection(place.connection)?.name
        return name.map { "\($0) · Tables" } ?? "Tables"
    }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        var settings = ["connection": place.connection]
        settings["database"] = place.database
        settings["schema"] = place.schema
        settings["order"] = order.column
        if !order.isAscending { settings["descending"] = "yes" }
        return settings
    }

    func apply(_ appearance: Appearance) {
        let background = appearance.backgroundColor
        font = GridCell.evenDigits(appearance.appFont)
        textColor = NSColor(hex: appearance.textHex) ?? .textColor
        borderColor = textColor.withAlphaComponent(0.08)
        rowColor = background.blended(withFraction: 0.03, of: textColor) ?? background
        stripeColor = background.blended(withFraction: 0.06, of: textColor) ?? background
        padded.edgeColor = background
        table.backgroundColor = background
        scroll.backgroundColor = background
        table.rowHeight = GridCell.rowHeight(for: font)
        bar.fill = background.blended(withFraction: 0.11, of: textColor) ?? background
        refreshButton.style(text: textColor)
        label.font = appearance.appFont
        label.textColor = textColor.withAlphaComponent(0.7)
        makeColumns()
        table.reloadData()
    }

    func viewDidAttach() { if isStale { load() } }

    func terminate() {
        reading?.cancel()
        renaming = nil
    }

    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
        menu = { _, _ in [] }
        onOpenTable = { _ in }
        onRename = { _, _ in false }
    }

    // MARK: Reading

    /// Reads the tables again. Those there are stay in view meanwhile, and
    /// also when that fails.
    func load() {
        isStale = false
        reading?.cancel()
        say("Reading…")
        reading = Task { [weak self, store, place] in
            do {
                guard let store else { return }
                let found = try await store.tables(place.connection, database: place.database, schema: place.schema)
                guard !Task.isCancelled else { return }
                self?.show(found)
            } catch {
                guard !Task.isCancelled else { return }
                self?.say(ConnectionStore.describe(error))
            }
        }
    }

    /// Reads them again once something has changed the database from here: at
    /// once when the tab is in view, or else when it next is.
    private func watch() {
        guard let store else { return }
        withObservationTracking {
            revision = store.revision(place.connection, database: place.database)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let known = revision
                watch()
                // It hears of the changes to every database, on any connection.
                guard revision != known else { return }
                isStale = true
                if view.window != nil { load() }
            }
        }
    }

    private func show(_ found: TableList) {
        let count = found.rows.count
        say(count == 1 ? "1 table" : "\(count.formatted()) tables")
        if renaming == nil { put(found) } else { held = found }
    }

    private func put(_ found: TableList, selecting picked: [CatalogObject]? = nil) {
        // Without rows, the columns are only as wide as their headers.
        let hasWidths = list?.columns == found.columns && list?.rows.isEmpty == false
        list = found
        if !hasWidths { makeColumns() }
        arrange(selecting: picked)
    }

    private func say(_ text: String) {
        label.stringValue = text
        stack.needsLayout = true
        bar.needsLayout = true
    }

    /// Puts the rows in order, with the same ones selected.
    private func arrange(selecting picked: [CatalogObject]? = nil) {
        let picked = picked ?? self.picked
        let column = order.column.flatMap { name in list?.columns.firstIndex { $0.name == name } }
        rows = list?.sorted(by: column, ascending: order.isAscending) ?? []
        table.reloadData()
        table.selectRowIndexes(IndexSet(rows.indices.filter { picked.contains(rows[$0].table) }), byExtendingSelection: false)
        showOrder()
    }

    /// Sorts by a column, or by the tables' names for nil: the other way round
    /// if it does already. Numbers start with the largest.
    func sort(by column: Int?) {
        finishRenaming(takesName: true)
        let found = column.flatMap { place in list.flatMap { $0.columns.indices.contains(place) ? $0.columns[place] : nil } }
        if order.column == found?.name {
            order.isAscending.toggle()
        } else {
            order = Order(column: found?.name, isAscending: found.map { $0.kind == .text } ?? true)
        }
        arrange()
        table.scrollRowToVisible(0)
    }

    // MARK: Text

    /// What a cell says, and whether it stands for something not known.
    static func text(_ value: String?, _ kind: TableList.Column.Kind) -> (text: String, isUnknown: Bool) {
        guard let value else { return kind == .estimate ? ("unknown", true) : ("", false) }
        func digits() -> String { Decimal(string: value)?.formatted() ?? value }
        return switch kind {
        case .text: (QueryText.cell(value), false)
        case .number: (digits(), false)
        case .estimate: ("~" + digits(), false)
        case .bytes: (Int64(value)?.formatted(.byteCount(style: .memory, spellsOutZero: false)) ?? value, false)
        }
    }

    // MARK: Renaming

    /// Turns the name in a table's row into a field, all of it selected.
    func beginRenaming(_ object: CatalogObject) {
        finishRenaming(takesName: true)
        guard let row = rows.firstIndex(where: { $0.table == object }) else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(0)
        let field = NSTextField(string: object.name)
        field.font = font
        field.focusRingType = .none
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Name")
        field.delegate = self
        // On the table and not in the cell, which is used again for another
        // row once this one is out of sight.
        let cell = table.frameOfCell(atColumn: 0, row: row)
        let height = field.fittingSize.height
        field.frame = NSRect(x: cell.minX + 2, y: (cell.midY - height / 2).rounded(), width: max(cell.width - 4, 0), height: height)
        table.addSubview(field)
        table.nameField = field
        renaming = (object, field)
        table.window?.makeFirstResponder(field)
    }

    /// Takes the field away. The row has its old name until the server has
    /// given the table the new one.
    func finishRenaming(takesName: Bool) {
        guard let (object, field) = renaming else { return }
        // First: taking the field away ends its editing, which comes here too.
        renaming = nil
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let hadKeyboard = field.currentEditor() != nil
        field.removeFromSuperview()
        if hadKeyboard { table.window?.makeFirstResponder(table) }
        if let found = held {
            held = nil
            put(found)
        }
        guard takesName, !name.isEmpty, name != object.name else { return }
        Task {
            guard await onRename(object, name) else { return }
            guard var found = held ?? list else { return }
            var renamed = object
            renamed.name = name
            for row in found.rows.indices where found.rows[row].table == object { found.rows[row].table = renamed }
            // The rows stay where they are under the field of the next one.
            guard renaming == nil else { return held = found }
            // Another may have been selected since.
            put(found, selecting: picked.map { $0 == object ? renamed : $0 })
        }
    }

    // MARK: What a row does

    /// The tables selected.
    private var picked: [CatalogObject] {
        table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].table : nil }
    }

    /// The one table selected.
    private var selected: CatalogObject? { picked.count == 1 ? picked[0] : nil }

    func menuGroups(of object: CatalogObject) -> [[ConnectionsMenuItem]] {
        menu(
            object,
            RowActions(
                open: { [weak self] in self?.onOpenTable(object) },
                rename: { [weak self] in self?.beginRenaming(object) },
                refresh: { [weak self] in self?.load() }))
    }

    /// Does what the selected table's menu has a shortcut for.
    func press(_ shortcut: ConnectionsMenuItem.Shortcut) -> Bool {
        if shortcut == .refresh {
            load()
            return true
        }
        guard let selected, let item = menuGroups(of: selected).joined().first(where: { $0.shortcut == shortcut }),
            case .perform(let perform) = item.action
        else { return false }
        if item.isEnabled { perform() } else { NSSound.beep() }
        return true
    }

    @objc private func openClicked() {
        if rows.indices.contains(table.clickedRow) { onOpenTable(rows[table.clickedRow].table) }
    }

    @objc private func refreshClicked() { load() }

    // MARK: Building

    private func build() {
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.menu = NSMenu()
        table.menu?.delegate = self
        table.menu?.autoenablesItems = false
        // Whole numbers of bytes and rows, as a spreadsheet takes them.
        table.rows = { [weak self] indexes in
            guard let rows = self?.rows else { return [] }
            return indexes.compactMap { rows.indices.contains($0) ? [rows[$0].table.name] + rows[$0].values : nil }
        }
        table.onReturn = { [weak self] in
            guard let self, let selected else { return false }
            onOpenTable(selected)
            return true
        }
        table.onShortcut = { [weak self] in self?.press($0) ?? false }
        table.setAccessibilityLabel("Tables")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        label.maximumNumberOfLines = 6
        label.isSelectable = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        bar = ToolbarStrip(
            RowView(leading: [], flexible: label, trailing: [refreshButton], spacing: 8),
            padding: NSSize(width: PaddedView.padding, height: 2))
        stack = StackedView(top: bar, bottom: nil, gap: 0, rest: scroll)
        padded.contentInset = 0
        padded.content = stack
    }

    /// The name's column, then the driver's, each as wide as what its first rows have in it.
    private func makeColumns() {
        for column in table.tableColumns { table.removeTableColumn(column) }
        guard let list else { return }
        let sample = list.rows.prefix(200)
        let headerFont = GridHeaderCell.font(for: font)
        func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        func add(_ id: Int, _ name: String, isNumber: Bool, _ texts: [String]) {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(id)"))
            let header = GridHeaderCell(textCell: name)
            header.font = headerFont
            header.textColor = textColor
            header.alignment = isNumber ? .right : .left
            column.headerCell = header
            // With room for the arrow of the column the rows are sorted by.
            let widest = texts.reduce(width(name + GridHeaderCell.arrow(1), headerFont)) { max($0, width($1, font)) }
            column.width = min(max((widest + GridCell.padding.width * 2 + 2).rounded(.up), 48), 360)
            column.minWidth = 24
            table.addTableColumn(column)
        }
        add(-1, "Name", isNumber: false, sample.map(\.table.name))
        for (place, column) in list.columns.enumerated() {
            add(
                place, column.name, isNumber: column.kind != .text,
                sample.map { Self.text($0.values.indices.contains(place) ? $0.values[place] : nil, column.kind).text })
        }
        showOrder()
    }

    /// Marks the column the rows are sorted by.
    private func showOrder() {
        for column in table.tableColumns {
            let isSorted = column.headerCell.stringValue == (order.column ?? "Name")
            (column.headerCell as? GridHeaderCell)?.tag = !isSorted ? 0 : order.isAscending ? 1 : -1
        }
        table.headerView?.needsDisplay = true
    }
}

extension TableListPane: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let place = tableColumn.flatMap({ Int($0.identifier.rawValue) }), rows.indices.contains(row), let list
        else { return nil }
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? GridCell ?? GridCell()
        cell.identifier = Self.cellID
        guard list.columns.indices.contains(place) else {
            cell.show(QueryText.cell(rows[row].table.name), font: font, color: textColor)
            return cell
        }
        let kind = list.columns[place].kind
        let values = rows[row].values
        let shown = Self.text(values.indices.contains(place) ? values[place] : nil, kind)
        cell.show(
            shown.text, font: font, color: shown.isUnknown ? textColor.withAlphaComponent(0.4) : textColor,
            alignment: kind == .text ? .left : .right)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? GridRowView ?? GridRowView()
        view.identifier = Self.rowID
        view.fill = row % 2 == 1 ? stripeColor : rowColor
        view.border = borderColor
        view.needsDisplay = true
        return view
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        sort(by: Int(tableColumn.identifier.rawValue).flatMap { $0 < 0 ? nil : $0 })
    }
}

extension TableListPane: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(table.clickedRow) else {
            return menu.addItem(ActionMenuItem(title: "Refresh") { [weak self] in self?.load() })
        }
        menu.fill(menuGroups(of: rows[table.clickedRow].table))
    }
}

extension TableListPane: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline): finishRenaming(takesName: true)
        case #selector(NSResponder.cancelOperation): finishRenaming(takesName: false)
        default: return false
        }
        return true
    }

    /// A click elsewhere takes what was typed, as in the Connections panel.
    func controlTextDidEndEditing(_ note: Notification) {
        guard let field = note.object as? NSTextField else { return }
        // Later: it may put up an alert, and the window is changing its first responder.
        Task { [weak self] in
            if self?.renaming?.field === field { self?.finishRenaming(takesName: true) }
        }
    }
}

extension NSMenu {
    /// Items as the Connections panel's rows have them, a line between groups.
    @MainActor func fill(_ groups: [[ConnectionsMenuItem]]) {
        autoenablesItems = false
        for (place, group) in groups.enumerated() {
            if place > 0 { addItem(.separator()) }
            for item in group {
                switch item.action {
                case .perform(let perform):
                    let added = ActionMenuItem(title: item.title) { perform() }
                    added.isEnabled = item.isEnabled
                    if let shortcut = item.shortcut { added.keyEquivalent = String(shortcut.rawValue) }
                    addItem(added)
                case .submenu(let items):
                    let added = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
                    let submenu = NSMenu()
                    submenu.fill([items])
                    added.submenu = submenu
                    addItem(added)
                }
            }
        }
    }
}

/// The grid of tables: Return opens the selected one, and the shortcuts of
/// its menu work while the grid has the keyboard.
final class TableListView: ResultTableView {
    var onReturn: (() -> Bool)?
    var onShortcut: ((ConnectionsMenuItem.Shortcut) -> Bool)?
    /// Over the cell whose name is being changed.
    weak var nameField: NSTextField?

    /// A row comes into being when it is first drawn, or scrolled to again,
    /// and would cover the field. Sorted and not added again, the field keeps
    /// the keyboard.
    override func didAdd(_ rowView: NSTableRowView, forRow row: Int) {
        super.didAdd(rowView, forRow: row)
        guard let nameField, nameField.superview === self, subviews.last !== nameField else { return }
        sortSubviews(
            { one, other, _ in
                one is NSTextField ? .orderedDescending : other is NSTextField ? .orderedAscending : .orderedSame
            }, context: nil)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isEmpty, [36, 76].contains(event.keyCode), onReturn?() == true { return }
        super.keyDown(with: event)
    }

    /// Another command may have the same key, and the menu bar would take it first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, let shortcut = ConnectionsMenuItem.Shortcut(event), onShortcut?(shortcut) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
