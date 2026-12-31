import AppKit
import DatabaseDriver
import SwiftUI
import TTYrantKit

/// One item of a row's context menu.
@MainActor
struct ConnectionsMenuItem {
    /// A key that works, with Command, on the selected row while the tree has
    /// the keyboard.
    enum Shortcut: Character {
        case edit = "e"
        case refresh = "r"
        /// Command-Delete, as in every panel.
        case delete = "\u{8}"

        /// Nil for a key that is none of them.
        init?(_ event: NSEvent) {
            guard let chord = KeyChord(event: event), chord.modifiers == .command else { return nil }
            if [51, 117].contains(event.keyCode) { self = .delete; return }
            guard chord.key.count == 1, let key = chord.key.first else { return nil }
            self.init(rawValue: key)
        }
    }

    enum Action {
        case perform(@MainActor () -> Void)
        case submenu([ConnectionsMenuItem])
    }

    let title: String
    var shortcut: Shortcut?
    var isEnabled = true
    let action: Action

    init(_ title: String, _ shortcut: Shortcut? = nil, isEnabled: Bool = true, perform: @escaping @MainActor () -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        action = .perform(perform)
    }

    init(_ title: String, submenu: [ConnectionsMenuItem]) {
        self.title = title
        action = .submenu(submenu)
    }
}

extension ConnectionsPanelModel {
    // MARK: Context menus

    /// A row's context menu, in groups with a line between them. Every row
    /// has them in one order: open and make, take away, copy, refresh. An item
    /// that cannot be used on the row is left out.
    func menu(for row: ConnectionsRow) -> [[ConnectionsMenuItem]] {
        let groups: [[ConnectionsMenuItem]] =
            switch row.content {
            case .connection(let connection): connectionMenu(row, connection)
            case .database(let name): databaseMenu(row, name)
            case .schema(let node):
                [
                    [newQuery(row)],
                    creatable(inSchema: node.name, on: row.connection)
                        .filter { [.table, .view, .function, .procedure].contains($0) }.map { new($0, row) },
                    [copyName(row)],
                    [refresh(row)],
                ]
            case .folder(let folder, _):
                [
                    (folder == .tables ? tableList(row) : [])
                        + creatable(in: folder, database: row.database, schema: row.schema, on: row.connection).map { new($0, row) }
                        + [newQuery(row)],
                    [refresh(row)],
                ]
            case .object(let node): objectMenu(row, node)
            case .column: [[copy(row)], [refresh(row)]]
            case .queries(let queries): [[newQuery(row)], queriesInFinder(row, queries), [refresh(row)]]
            case .query(let query):
                [
                    [
                        .init("Open Query") { self.onOpenSavedQuery(query) },
                        .init("Run Query") { self.onRunSavedQuery(query) },
                        newQuery(row),
                    ],
                    [
                        .init("Rename") { self.beginRenaming(query) },
                        .init("Duplicate") { self.onDuplicateSavedQuery(query) },
                    ],
                    [.init("Delete…", .delete) { self.onDeleteSavedQuery(query) }],
                    [copyName(row)] + queryInFinder(query),
                    [refresh(row)],
                ]
            case .connecting, .connectionFailed, .reading, .readingFailed, .notReadable, .nothing: []
            }
        return groups.filter { !$0.isEmpty }
    }

    /// Does what the selected row's menu has a shortcut for. False when it
    /// has none, so that the key does what it does elsewhere.
    func press(_ shortcut: ConnectionsMenuItem.Shortcut) -> Bool {
        guard let row = selectedRow, let item = menu(for: row).joined().first(where: { $0.shortcut == shortcut }),
            case .perform(let perform) = item.action
        else { return false }
        if item.isEnabled { perform() } else { NSSound.beep() }
        return true
    }

    private func connectionMenu(_ row: ConnectionsRow, _ connection: SavedConnection) -> [[ConnectionsMenuItem]] {
        let id = connection.id
        let hasDriver = store.driver(of: connection) != nil
        let state = store.state(id)
        var isConnected = false
        if case .connected = state { isConnected = true }
        let isOff = state == .disconnected && !store.isLive(id)
        return [
            (hasDriver ? [newQuery(row)] : [])
                + (canCreateDatabases(on: id) ? [.init("New Database…") { self.onNewDatabase(id) }] : []),
            [
                .init("Edit Connection…", .edit) { self.onEdit(id) },
                .init("Duplicate Connection") {
                    Task { if let copy = await self.store.duplicate(id) { self.selected = copy.id } }
                },
            ],
            [copyName(row)],
            hasDriver
                ? [
                    isOff
                        ? .init("Connect") { self.connect(id) } : .init("Disconnect") { self.onDisconnect(id, nil) },
                    .init("Refresh", .refresh, isEnabled: isConnected) { self.store.refresh(id) },
                ] : [],
            [.init("Remove Connection…", .delete) { self.onRemove(id) }],
        ]
    }

    private func databaseMenu(_ row: ConnectionsRow, _ name: String) -> [[ConnectionsMenuItem]] {
        let id = row.connection
        let catalog = store.catalog(id, database: name)
        let isOff =
            switch catalog {
            case .loaded?, .loading?: false
            case .failed?: true
            case .unavailable?, nil: !store.isLive(id, database: name)
            }
        // With schemas, a table is created in one of those.
        let makesTables = !hasSchemas(id) && creatable(in: .tables, database: name, schema: nil, on: id).contains(.table)
        return [
            [newQuery(row)] + (hasSchemas(id) ? [] : tableList(row)) + (makesTables ? [new(.table, row)] : []),
            canDrop(database: name, on: id) ? [.init("Drop Database…", .delete) { self.onDropDatabase(id, name) }] : [],
            [copyName(row)],
            [
                isOff
                    ? .init("Connect") { self.openDatabase(id, name) }
                    : .init("Disconnect") { self.onDisconnect(id, name) },
                refresh(row, isEnabled: catalog != nil),
            ],
        ]
    }

    /// The menu a table has in the tree, for a list of them that opens,
    /// renames and refreshes in its own way.
    func menu(
        for table: CatalogObject, on id: String, database: String?, _ own: TableListPane.RowActions
    ) -> [[ConnectionsMenuItem]] {
        let node = CatalogNode(name: table.name, kind: table.kind.rawValue)
        let row = ConnectionsRow(
            id: "", depth: 0, connection: id, database: database, schema: table.schema, content: .object(node))
        return objectMenu(row, node, own).filter { !$0.isEmpty }
    }

    /// Of a table, a view, a function or a procedure.
    private func objectMenu(
        _ row: ConnectionsRow, _ node: CatalogNode, _ own: TableListPane.RowActions? = nil
    ) -> [[ConnectionsMenuItem]] {
        guard let object = CatalogObject(node, schema: row.schema) else { return [[copy(row)], [refresh(row)]] }
        let (id, database) = (row.connection, row.database)
        let isTable = CatalogFolder.tables.kinds.contains(object.kind)
        // What New makes: a plain table beside a foreign one, and the same for views.
        let kind: CatalogObject.Kind = object.kind.isRoutine ? object.kind : isTable ? .table : .view

        var first: [ConnectionsMenuItem] = []
        if !object.kind.isRoutine {
            first.append(.init(isTable ? "Open Table" : "Open View") { own.map { $0.open() } ?? self.activate(row) })
        }
        if canDesign(object, database: database, on: id) {
            first.append(.init("Design Table…", .edit) { self.onDesignTable(id, database, object) })
        }
        if canEdit(object, database: database, on: id) {
            first.append(.init("Edit \(object.kind.rawValue.capitalized)…", .edit) { self.edit(object, database: database, on: id) })
        }
        let creatable = CatalogFolder.allCases.flatMap {
            self.creatable(in: $0, database: database, schema: row.schema, on: id)
        }
        if creatable.contains(kind) { first.append(new(kind, row)) }
        if let call = call(node, schema: row.schema, on: id) {
            first.append(.init("Execute…") { self.onExecute(id, database, row.schema, call) })
        }
        first.append(newQuery(row))

        let canChange = canChangeTables(database: database, schema: row.schema, on: id)
        let changes = canChange ? TableChange.choices(for: object.kind) : []
        return [
            first,
            isTable && canChange ? [.init("Rename") { own.map { $0.rename() } ?? self.beginRenaming(row, object) }] : [],
            changes.map { change in
                .init(change.title(for: object.kind), change == .drop ? .delete : nil) {
                    self.onChangeTable(id, database, object, change)
                }
            },
            duplicate(row, object) + (object.kind.isRoutine ? [] : [export(row, object, isTable: isTable)])
                + (isTable && canChange ? maintain(row, object) : []),
            [copy(row, ddlOf: object), .init("View DDL") { self.onViewDDL(id, database, object) }],
            [own.map { own in .init("Refresh", .refresh) { own.refresh() } } ?? refresh(row)],
        ]
    }

    // MARK: Items

    private func newQuery(_ row: ConnectionsRow) -> ConnectionsMenuItem {
        .init("New Query") { self.onOpenQuery(row.connection, row.database, row.schema) }
    }

    /// Of the schema the row is in, or of its database where there are none.
    private func tableList(_ row: ConnectionsRow) -> [ConnectionsMenuItem] {
        guard store.saved.connection(row.connection).flatMap(store.driver)?.capabilities.hasTableList == true else { return [] }
        return [.init("Table List") { self.onListTables(row.connection, row.database, row.schema) }]
    }

    private func new(_ kind: CatalogObject.Kind, _ row: ConnectionsRow) -> ConnectionsMenuItem {
        .init("New \(kind.rawValue.capitalized)…") { self.onCreate(row.connection, row.database, row.schema, kind) }
    }

    /// Reads the row's database again and leaves the tree as it is meanwhile.
    private func refresh(_ row: ConnectionsRow, isEnabled: Bool = true) -> ConnectionsMenuItem {
        .init("Refresh", .refresh, isEnabled: isEnabled) {
            self.store.reread(row.connection, database: row.database)
        }
    }

    private func export(_ row: ConnectionsRow, _ object: CatalogObject, isTable: Bool) -> ConnectionsMenuItem {
        guard isTable else { return .init("Export View…") { self.onExport(row.connection, row.database, object, .data) } }
        return .init(
            "Export Table",
            submenu: TableExport.choices(for: object.kind).map { export in
                .init("\(export.rawValue)…") { self.onExport(row.connection, row.database, object, export) }
            })
    }

    private func duplicate(_ row: ConnectionsRow, _ object: CatalogObject) -> [ConnectionsMenuItem] {
        guard canDuplicate(object, database: row.database, on: row.connection) else { return [] }
        return [.init("Duplicate Table…") { self.onDuplicateTable(row.connection, row.database, object) }]
    }

    /// Kinds of one thing are in a submenu of their own. One that asks first has a "…".
    private func maintain(_ row: ConnectionsRow, _ object: CatalogObject) -> [ConnectionsMenuItem] {
        let offered = maintenance(of: object, on: row.connection)
        func item(_ title: String, _ maintenance: TableMaintenance) -> ConnectionsMenuItem {
            .init(maintenance.warning == nil ? title : title + "…") {
                self.onMaintainTable(row.connection, row.database, object, maintenance)
            }
        }
        var items: [ConnectionsMenuItem] = []
        var names: Set<String> = []
        for maintenance in offered where names.insert(maintenance.name).inserted {
            let title = "\(maintenance.name) \(maintenance.object)"
            let variants = offered.filter { $0.name == maintenance.name }
            items.append(
                variants.count == 1
                    ? item(title, maintenance) : .init(title, submenu: variants.map { item($0.variant ?? "Plain", $0) }))
        }
        return items.isEmpty ? [] : [.init("Maintenance", submenu: items)]
    }

    private func copyName(_ row: ConnectionsRow) -> ConnectionsMenuItem {
        .init("Copy Name") { Self.copy(row.name ?? "") }
    }

    private func copy(_ row: ConnectionsRow, ddlOf object: CatalogObject? = nil) -> ConnectionsMenuItem {
        var items: [ConnectionsMenuItem] = [.init("Name") { Self.copy(row.name ?? "") }]
        if let name = qualifiedName(of: row) { items.append(.init("Qualified Name") { Self.copy(name) }) }
        if let object { items.append(.init("DDL") { self.onCopyDDL(row.connection, row.database, object) }) }
        return .init("Copy", submenu: items)
    }

    private func queriesInFinder(_ row: ConnectionsRow, _ queries: [SavedQuery]) -> [ConnectionsMenuItem] {
        guard let files = store.queries.files else { return [] }
        let folder = files.folder(connection: row.connection, database: row.database ?? ConnectionStore.onlyDatabase)
        // The folder is made when the first query is saved.
        return [
            .init("Show in Finder", isEnabled: !queries.isEmpty) {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
        ]
    }

    private func queryInFinder(_ query: SavedQuery) -> [ConnectionsMenuItem] {
        guard let files = store.queries.files else { return [] }
        return [.init("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([files.url(query)]) }]
    }
}

/// A row's context menu as SwiftUI draws it.
struct ConnectionsRowMenu: View {
    let model: ConnectionsPanelModel
    let row: ConnectionsRow

    var body: some View {
        let groups = model.menu(for: row)
        ForEach(groups.indices, id: \.self) { place in
            if place > 0 { Divider() }
            Items(items: groups[place])
        }
    }

    private struct Items: View {
        let items: [ConnectionsMenuItem]

        var body: some View {
            ForEach(items.indices, id: \.self) { place in
                let item = items[place]
                switch item.action {
                case .submenu(let items):
                    Menu(item.title) { Items(items: items) }
                case .perform(let perform):
                    // The shortcut is only shown here: the tree's view takes the key.
                    Button(item.title, action: perform)
                        .keyboardShortcut(item.shortcut.map { KeyboardShortcut(KeyEquivalent($0.rawValue)) })
                        .disabled(!item.isEnabled)
                }
            }
        }
    }
}
