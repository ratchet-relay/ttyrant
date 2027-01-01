import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// The table a designer tab is on, and where that table is.
struct TablePlace: Equatable {
    var connection: String
    /// Nil for a driver without databases to choose from.
    var database: String?
    var schema: String?
    /// Nil for a table that is not made yet.
    var table: String?

    var object: CatalogObject { CatalogObject(kind: .table, schema: schema, name: table ?? "") }
}

/// A table being designed, and where that stands. It holds no connection:
/// each thing it asks the database is asked on one of its own.
@MainActor
@Observable
final class TableDesignModel {
    enum Phase: Equatable {
        /// Not read yet: a tab reads its table when it is first looked at.
        case waiting
        case loading
        case failed(String)
        case ready
    }

    enum Page: String, CaseIterable {
        case columns = "Columns"
        case indexes = "Indexes"
        case foreignKeys = "Foreign Keys"
        case constraints = "Constraints"
        case triggers = "Triggers"
        case options = "Options"
    }

    private(set) var place: TablePlace
    private(set) var phase: Phase
    var design: TableDesign {
        didSet { if design != oldValue { onChange() } }
    }
    /// What of the table the grid shows.
    var page = Page.columns {
        didSet { if page != oldValue { loadTablesIfNeeded() } }
    }
    /// What the database holds, for a foreign key to point at, where the
    /// panel has not read it.
    private var readCatalog: [CatalogNode]?
    private(set) var isReadingTables = false
    /// Why the tables could not be read.
    private(set) var tablesProblem: String?
    /// The foreign keys picked in their grid.
    var pickedForeignKeys: Set<TableDesign.ForeignKey.ID> = []
    /// The foreign key whose name the grid is to put the keyboard in.
    var foreignKeyToEdit: TableDesign.ForeignKey.ID?
    /// As for the foreign keys, of the unique and check constraints.
    var pickedConstraints: Set<TableDesign.Constraint.ID> = []
    var constraintToEdit: TableDesign.Constraint.ID?
    /// And of the indexes.
    var pickedIndexes: Set<TableDesign.Index.ID> = []
    var indexToEdit: TableDesign.Index.ID?
    /// And of the triggers.
    var pickedTriggers: Set<TableDesign.Trigger.ID> = []
    var triggerToEdit: TableDesign.Trigger.ID?
    /// The statements of functions left out of what is saved, as their
    /// triggers run others, by trigger.
    private var functionsSetAside: [TableDesign.Trigger.ID: String] = [:]
    /// What the functions of new triggers started from.
    @ObservationIgnored private var functionTemplates: [TableDesign.Trigger.ID: String] = [:]
    /// Where the database points in the statement of a trigger, or of its
    /// function, that was last saved.
    private(set) var mark: CodeEditor.Mark?
    /// The one trigger picked, whose statement shows under the grid.
    var pickedTrigger: TableDesign.Trigger? {
        pickedTriggers.count == 1 ? design.triggers.first { pickedTriggers.contains($0.id) } : nil
    }
    /// The rows picked in the grid, for the toolbar to act on.
    var selection: Set<TableDesign.Row.ID> = []
    /// The one row picked, whose details show under the grid.
    var selected: TableDesign.Row.ID? { selection.count == 1 ? selection.first : nil }
    /// The row whose name the grid is to put the keyboard in.
    var rowToEdit: TableDesign.Row.ID?
    /// Statements failed after others were done: what the tab started from
    /// is not what the database has.
    private(set) var isHalfApplied = false
    /// As when half applied, but it was renamed while it was being edited.
    private(set) var wasRenamedInEdit = false
    /// How much of the height the grid has; the SQL under it has the rest.
    @ObservationIgnored var gridShare: CGFloat = 0.72
    /// And how much a trigger has of the height it shares with its function,
    /// which is the longer one.
    @ObservationIgnored var triggerShare: CGFloat = 0.3
    /// What the server has for columns; until it is read, nothing is ruled out.
    private(set) var choices = ColumnChoices()
    @ObservationIgnored private var hasAskedForChoices = false
    /// Why the review could not be shown, until something is edited.
    private(set) var problem: String?
    /// That the statements ran, until something is edited: the sheet that
    /// ran them is gone by then, and the table reads as it did before.
    private(set) var applied: String?

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var text = NSColor.textColor
    var background = NSColor.black
    var sqlColors = EditorColors(Appearance())
    /// How the editors of a trigger help, as in a query tab.
    var assistance = EditorAssistance(Appearance())

    @ObservationIgnored private weak var store: ConnectionStore?
    /// What a trigger is completed from, but for the table's own columns.
    @ObservationIgnored let names: EditorNames
    /// The title may have changed.
    @ObservationIgnored var onChange: () -> Void = {}
    /// Shows the statements to the user, who may run them.
    @ObservationIgnored var onReview: (TableDesignReview) -> Void = { _ in }
    /// Asks before edits are thrown away: the question, and the button.
    @ObservationIgnored var confirm: @MainActor (String, String) -> Bool = {
        Confirm.ask($0, detail: "The changes you made here are lost. The database stays as it is.", button: $1)
    }

    init(place: TablePlace, store: ConnectionStore?) {
        self.place = place
        self.store = store
        names = EditorNames(connection: place.connection, database: place.database, store: store)
        design = TableDesign(creating: place.object)
        phase = place.table == nil ? .ready : .waiting
    }

    var driver: (any DatabaseDriver)? {
        store.flatMap { store in store.saved.connection(place.connection).flatMap(store.driver) }
    }
    var capabilities: DriverCapabilities { driver?.capabilities ?? DriverCapabilities() }
    var isNew: Bool { design.original == nil }
    var isEdited: Bool { phase == .ready && design.isEdited }
    var name: String { place.table ?? (design.table.name.isEmpty ? "New table" : design.table.name) }
    var canReview: Bool { phase == .ready && !isHalfApplied && isEdited }

    /// Whether the table is on a saved connection, and in that database of it
    /// when one is given.
    func isOn(_ connection: String, database: String?) -> Bool {
        place.connection == connection
            && (database == nil || (place.database ?? store?.ownDatabase(of: connection)) == database)
    }

    /// Such as `app.public on Production`.
    var whereItIs: String {
        let container = [place.database, place.schema].compactMap { $0 }.joined(separator: ".")
        let connection = store?.saved.connection(place.connection)?.name ?? "a connection that is gone"
        return container.isEmpty ? "On \(connection)" : "In \(container) on \(connection)"
    }

    // MARK: Reading

    /// Reads the table, unless it was read, or is being.
    func loadIfNeeded() {
        if phase == .waiting { return load() }
        // A new table has nothing to read but what it can be made with.
        guard isNew, !hasAskedForChoices else { return }
        hasAskedForChoices = true
        let (place, store) = (place, store)
        Task { [weak self] in
            let read = try? await store?.readForDesign(place.connection, database: place.database, table: nil)
            if let choices = read?.choices { self?.choices = choices }
        }
    }

    /// Reads the table as it is now; what was edited is forgotten. After the
    /// statements ran, what was picked stays picked, and the tab says so.
    func load(afterApplying applied: String? = nil) {
        guard place.table != nil, phase != .loading else { return }
        phase = .loading
        problem = nil
        self.applied = nil
        let (place, store) = (place, store)
        Task { [weak self] in
            do {
                guard let store else { throw DatabaseError(kind: .connection, message: "The connection is no longer there.") }
                let read = try await store.readForDesign(place.connection, database: place.database, table: place.object)
                guard let self, self.place == place, let description = read.description else { return }
                choices = read.choices ?? choices
                show(description, keepingPicks: applied != nil)
                self.applied = applied
            } catch {
                guard let self, self.place == place else { return }
                phase = .failed(ConnectionStore.describe(error))
                onChange()
            }
        }
    }

    /// The table has another name now. It is read again under that one, by a
    /// tab not looked at yet once it is. Edits made while the statement ran
    /// are kept in view, but were made to the table as it was.
    func tableWasRenamed(to name: String) {
        let (wasEdited, wasRead) = (isEdited, phase != .waiting)
        place.table = name
        if wasEdited {
            isHalfApplied = true
            wasRenamedInEdit = true
        } else if wasRead {
            phase = .waiting
            load()
        }
        onChange()
    }

    /// A trigger that was picked is picked again by its name, so its
    /// statement stays in view: the table just read numbers them anew.
    private func show(_ description: TableDescription, keepingPicks: Bool = false) {
        let triggers = keepingPicks ? Set(pickedTriggerRows.map(\.value.name)) : []
        design = TableDesign(editing: place.object, description)
        problem = description.fixedReason
        (functionsSetAside, functionTemplates) = ([:], [:])
        isHalfApplied = false
        wasRenamedInEdit = false
        selection = []
        pickedForeignKeys = []
        pickedConstraints = []
        pickedIndexes = []
        pickedTriggers = Set(design.triggers.filter { triggers.contains($0.value.name) }.map(\.id))
        readCatalog = nil
        loadTablesIfNeeded()
        phase = .ready
        onChange()
    }

    /// Back to what the database has, once the user agrees to lose the edits.
    func reload() {
        guard phase != .loading else { return }
        if isEdited, !confirm("Discard the changes to “\(name)”?", "Discard") { return }
        if place.table == nil {
            design = TableDesign(creating: place.object)
            (functionsSetAside, functionTemplates) = ([:], [:])
            selection = []
            pickedForeignKeys = []
            pickedConstraints = []
            pickedIndexes = []
            pickedTriggers = []
            problem = nil
            applied = nil
        } else {
            load()
        }
    }

    // MARK: Editing

    func edit(_ change: (inout TableDesign) -> Void) {
        problem = nil
        applied = nil
        change(&design)
    }

    func addColumn() {
        guard phase == .ready, !isHalfApplied else { return }
        edit { selection = [$0.addColumn()] }
        rowToEdit = selected
    }

    private var picked: [TableDesign.Row] { design.rows.filter { selection.contains($0.id) } }
    /// Whether every row picked is already dropped, so the button brings them back.
    var keepsSelection: Bool { !picked.isEmpty && picked.allSatisfy(\.isDropped) }
    var canEditSelection: Bool { phase == .ready && !isHalfApplied && !picked.isEmpty }
    var canKeySelection: Bool { canEditSelection && picked.contains { !$0.isDropped } }

    func dropSelection() {
        guard canEditSelection else { return }
        let (ids, keeps) = (picked.map(\.id), keepsSelection)
        edit { design in ids.forEach { keeps ? design.keep($0) : design.drop($0) } }
        selection.formIntersection(design.rows.map(\.id))
    }

    /// Puts the rows picked in the primary key, or takes them out when all are in it.
    func keySelection() {
        guard canKeySelection else { return }
        let ids = picked.filter { !$0.isDropped }.map(\.id)
        let isIn = ids.allSatisfy(design.key.contains)
        edit { design in
            for id in ids where isIn || !design.key.contains(id) { design.setInKey(id, !isIn) }
        }
    }

    // MARK: Foreign keys

    /// A table a foreign key can point at.
    struct ReferencedTable: Equatable {
        /// Nil where the driver has no schemas.
        var schema: String?
        var name: String
        var columns: [String]
    }

    /// As the panel has it, which follows what is run elsewhere.
    private var catalog: [CatalogNode]? {
        if case .loaded(let nodes)? = store?.catalog(place.connection, database: place.database) { return nodes }
        return readCatalog
    }

    func loadTablesIfNeeded() {
        guard page == .foreignKeys, catalog == nil, !isReadingTables else { return }
        isReadingTables = true
        tablesProblem = nil
        let (place, store) = (place, store)
        Task { [weak self] in
            do {
                guard let store else { throw DatabaseError(kind: .connection, message: "The connection is no longer there.") }
                let nodes = try await store.readTables(place.connection, database: place.database)
                self?.readCatalog = nodes
            } catch {
                self?.tablesProblem = ConnectionStore.describe(error)
            }
            self?.isReadingTables = false
        }
    }

    /// Without the server's own, nor the one being designed.
    var referencedTables: [ReferencedTable] {
        guard let driver, let catalog else { return [] }
        func tables(_ nodes: [CatalogNode], in schema: String?) -> [ReferencedTable] {
            nodes.filter { $0.kind == CatalogObject.Kind.table.rawValue }.map { node in
                ReferencedTable(
                    schema: schema, name: node.name, columns: node.children.filter { $0.kind == "column" }.map(\.name))
            }
        }
        let all = driver.hasSchemas
            ? catalog.filter { !driver.isSystemSchema($0.name) }.flatMap { tables($0.children, in: $0.name) }
            : tables(catalog, in: nil)
        return all.filter { $0.schema != place.schema || $0.name != place.table }
    }

    /// The schema of a table a key points at, where it goes without saying.
    private func isHere(_ schema: String?) -> Bool {
        schema == nil || schema == (driver?.hasSchemas == false ? place.database : place.schema)
    }

    private func referencedTable(_ schema: String?, _ name: String) -> ReferencedTable? {
        let schema = driver?.hasSchemas == false ? nil : schema
        return referencedTables.first { $0.name == name && $0.schema == schema }
    }

    func addForeignKey() {
        guard phase == .ready, !isHalfApplied else { return }
        edit { pickedForeignKeys = [$0.addForeignKey()] }
        foreignKeyToEdit = pickedForeignKeys.first
    }

    private var pickedKeys: [TableDesign.ForeignKey] { design.foreignKeys.filter { pickedForeignKeys.contains($0.id) } }
    /// As `keepsSelection`.
    var keepsForeignKeys: Bool { !pickedKeys.isEmpty && pickedKeys.allSatisfy(\.isDropped) }
    var canEditForeignKeys: Bool { phase == .ready && !isHalfApplied && !pickedKeys.isEmpty }

    func dropForeignKeys() {
        guard canEditForeignKeys else { return }
        let (ids, keeps) = (pickedKeys.map(\.id), keepsForeignKeys)
        edit { design in ids.forEach { keeps ? design.keepForeignKey($0) : design.dropForeignKey($0) } }
        pickedForeignKeys.formIntersection(design.foreignKeys.map(\.id))
    }

    func text(in field: ForeignKeyField, of key: TableDesign.ForeignKey) -> String {
        return switch (field, key.value.reference) {
        case (.name, _): key.value.name
        case (.columns, _): names(key.value.columns)
        case (.table, nil), (.referencedColumns, nil): ""
        case (.table, .itself?): isNew ? "This table" : design.table.name
        case (.table, .table(let schema, let name, _)?): isHere(schema) ? name : "\(schema ?? "").\(name)"
        case (.referencedColumns, .itself(let columns)?): names(columns)
        case (.referencedColumns, .table(_, _, let columns)?): columns.joined(separator: ", ")
        case (.onDelete, _): key.value.onDelete
        case (.onUpdate, _): key.value.onUpdate
        }
    }

    private func names(_ ids: [TableDesign.Row.ID]) -> String {
        ids.compactMap { design[$0]?.name }.joined(separator: ", ")
    }

    /// The table's own columns, to put in a key or take out. `pick` makes
    /// what sets the key's columns.
    private func ownColumns(
        _ picked: [TableDesign.Row.ID], _ pick: ([TableDesign.Row.ID]) -> @MainActor () -> Void
    ) -> [DesignChoice] {
        design.rows.filter { (!$0.isDropped && !$0.column.name.isEmpty) || picked.contains($0.id) }.map { row in
            DesignChoice(title: row.column.name, isPicked: picked.contains(row.id), pick: pick(picked.toggling(row.id)))
        }
    }

    func choices(in field: ForeignKeyField, of id: TableDesign.ForeignKey.ID) -> [DesignChoice] {
        guard let value = design[foreignKey: id] else { return [] }
        func change(_ change: @escaping (inout TableDesign.ForeignKey.Value) -> Void) -> @MainActor () -> Void {
            {
                guard var value = self.design[foreignKey: id] else { return }
                change(&value)
                self.edit { $0[foreignKey: id] = value }
            }
        }
        func own(
            _ picked: [TableDesign.Row.ID], _ set: @escaping (inout TableDesign.ForeignKey.Value, [TableDesign.Row.ID]) -> Void
        ) -> [DesignChoice] {
            ownColumns(picked) { columns in change { set(&$0, columns) } }
        }
        func actions(_ path: WritableKeyPath<TableDesign.ForeignKey.Value, String>) -> [DesignChoice] {
            let (all, now) = (capabilities.foreignKeyActions, value[keyPath: path])
            return (all.contains(now) ? all : all + [now]).map { action in
                DesignChoice(title: action, isPicked: action == now, pick: change { $0[keyPath: path] = action })
            }
        }
        switch field {
        case .name: return []
        case .columns: return own(value.columns) { $0.columns = $1 }
        case .onDelete: return actions(\.onDelete)
        case .onUpdate: return actions(\.onUpdate)
        case .referencedColumns:
            switch value.reference {
            case nil: return []
            case .itself(let picked)?: return own(picked) { $0.reference = .itself($1) }
            case .table(let schema, let name, let picked)?:
                let known = referencedTable(schema, name)?.columns ?? []
                return (known + picked.filter { !known.contains($0) }).map { column in
                    DesignChoice(
                        title: column, isPicked: picked.contains(column),
                        pick: change { $0.reference = .table(schema: schema, name: name, columns: picked.toggling(column)) })
                }
            }
        case .table:
            var isItself = false
            if case .itself? = value.reference { isItself = true }
            let itself = DesignChoice(title: isNew ? "This table" : design.table.name, isPicked: isItself) {
                self.point(id, at: nil)
            }
            return [itself]
                + referencedTables.map { table in
                    var isPicked = false
                    if case .table(let schema, let name, _)? = value.reference {
                        isPicked = referencedTable(schema, name) == table
                    }
                    return DesignChoice(title: table.name, isPicked: isPicked, group: isHere(table.schema) ? nil : table.schema) {
                        self.point(id, at: table)
                    }
                }
        }
    }

    /// Points a key at another table, nil for the one being designed, and at
    /// that table's primary key: what a foreign key nearly always means.
    private func point(_ id: TableDesign.ForeignKey.ID, at table: ReferencedTable?) {
        guard let key = design.foreignKeys.first(where: { $0.id == id }) else { return }
        guard let table else {
            if case .itself? = key.value.reference { return }
            let primaryKey = design.key
            return edit { $0[foreignKey: id]?.reference = .itself(primaryKey) }
        }
        var schema = table.schema
        // Where there are no schemas, a key is read with its database: the same table still.
        if schema == nil, key.original?.referencedTable == table.name, key.original?.referencedSchema == place.database {
            schema = place.database
        }
        if case .table(schema, table.name, _)? = key.value.reference { return }
        let empty = TableDesign.ForeignKey.Reference.table(schema: schema, name: table.name, columns: [])
        edit { $0[foreignKey: id]?.reference = empty }
        let (place, store) = (place, store)
        Task { [weak self] in
            let object = CatalogObject(kind: .table, schema: table.schema, name: table.name)
            let read = try? await store?.readForDesign(place.connection, database: place.database, table: object)
            // Unless the user picked something else meanwhile.
            guard let self, let columns = read?.description?.primaryKey?.columns, design[foreignKey: id]?.reference == empty
            else { return }
            edit { $0[foreignKey: id]?.reference = .table(schema: schema, name: table.name, columns: columns) }
        }
    }

    // MARK: Unique and check constraints

    func addConstraint() {
        guard phase == .ready, !isHalfApplied else { return }
        edit { pickedConstraints = [$0.addConstraint()] }
        constraintToEdit = pickedConstraints.first
    }

    private var pickedOnes: [TableDesign.Constraint] { design.constraints.filter { pickedConstraints.contains($0.id) } }
    /// As `keepsSelection`.
    var keepsConstraints: Bool { !pickedOnes.isEmpty && pickedOnes.allSatisfy(\.isDropped) }
    var canEditConstraints: Bool { phase == .ready && !isHalfApplied && !pickedOnes.isEmpty }

    func dropConstraints() {
        guard canEditConstraints else { return }
        let (ids, keeps) = (pickedOnes.map(\.id), keepsConstraints)
        edit { design in ids.forEach { keeps ? design.keepConstraint($0) : design.dropConstraint($0) } }
        pickedConstraints.formIntersection(design.constraints.map(\.id))
    }

    func text(in field: ConstraintField, of constraint: TableDesign.Constraint) -> String {
        let value = constraint.value
        return switch field {
        case .name: value.name
        case .kind: value.kind.rawValue
        case .columns: value.kind == .unique ? names(value.columns) : ""
        case .expression: value.kind == .check ? value.expression : ""
        }
    }

    func choices(in field: ConstraintField, of id: TableDesign.Constraint.ID) -> [DesignChoice] {
        guard let value = design[constraint: id] else { return [] }
        switch field {
        case .name, .expression: return []
        case .kind:
            return TableDesign.Constraint.Kind.allCases.map { kind in
                DesignChoice(title: kind.rawValue, isPicked: kind == value.kind) {
                    self.edit { $0[constraint: id]?.kind = kind }
                }
            }
        case .columns:
            return ownColumns(value.columns) { columns in { self.edit { $0[constraint: id]?.columns = columns } } }
        }
    }

    // MARK: Indexes

    /// Whether an index of a method keeps its columns in order.
    func isOrdered(_ method: String) -> Bool { capabilities.orderedIndexMethods.contains(method) }

    func addIndex() {
        guard phase == .ready, !isHalfApplied else { return }
        let method = capabilities.indexMethods.first ?? ""
        edit { pickedIndexes = [$0.addIndex(.init(method: method))] }
        indexToEdit = pickedIndexes.first
    }

    private var pickedRows: [TableDesign.Index] { design.indexes.filter { pickedIndexes.contains($0.id) } }
    /// As `keepsSelection`.
    var keepsIndexes: Bool { !pickedRows.isEmpty && pickedRows.allSatisfy(\.isDropped) }
    var canEditIndexes: Bool { phase == .ready && !isHalfApplied && !pickedRows.isEmpty }

    func dropIndexes() {
        guard canEditIndexes else { return }
        let (ids, keeps) = (pickedRows.map(\.id), keepsIndexes)
        edit { design in ids.forEach { keeps ? design.keepIndex($0) : design.dropIndex($0) } }
        pickedIndexes.formIntersection(design.indexes.map(\.id))
    }

    /// Said under the indexes when one of them will be listed elsewhere once
    /// it is applied, and would seem to be lost.
    var indexNote: String? {
        guard let driver, capabilities.uniqueIndexesAreConstraints else { return nil }
        let moves = design.indexes.contains { index in
            index.value.isUnique && !design.isGone(index) && !index.value.parts.isEmpty
                && index.value.parts.allSatisfy { part in
                    if case .column = part.term { part.prefixLength == nil } else { false }
                }
        }
        return moves
            ? "\(driver.name) treats a unique index as a unique constraint: once applied, it is listed under Constraints." : nil
    }

    /// A part's column by its name now, or its expression.
    private func title(_ part: TableDesign.Index.Part) -> String {
        switch part.term {
        case .column(let id): design[id]?.name ?? ""
        case .expression(let text): "(\(text))"
        }
    }

    func text(in field: IndexField, of index: TableDesign.Index) -> String {
        switch field {
        case .name: return index.value.name
        case .unique: return index.value.isUnique ? "Yes" : "No"
        case .method: return index.value.method
        case .columns:
            var text = index.value.parts.map { part in
                title(part) + (part.prefixLength.map { "(\($0))" } ?? "") + (part.isDescending ? " DESC" : "")
            }.joined(separator: ", ")
            // Not changed here, but not to be missed either.
            if !index.included.isEmpty { text += " INCLUDE (\(names(index.included)))" }
            if let predicate = index.original?.predicate { text += " WHERE \(predicate)" }
            return text
        }
    }

    func choices(in field: IndexField, of id: TableDesign.Index.ID) -> [DesignChoice] {
        guard let index = design.indexes.first(where: { $0.id == id }) else { return [] }
        let value = index.value
        switch field {
        case .name: return []
        case .unique:
            return [true, false].map { isUnique in
                DesignChoice(title: isUnique ? "Yes" : "No", isPicked: isUnique == value.isUnique) {
                    self.edit { $0[index: id]?.isUnique = isUnique }
                }
            }
        case .method:
            let all = capabilities.indexMethods
            return (all.contains(value.method) ? all : all + [value.method]).map { method in
                DesignChoice(title: method, isPicked: method == value.method) {
                    guard var value = self.design[index: id], value.method != method else { return }
                    value.method = method
                    if !self.isOrdered(method) {
                        value.isUnique = false
                        for place in value.parts.indices { value.parts[place].isDescending = false }
                    }
                    self.edit { $0[index: id] = value }
                }
            }
        case .columns:
            func set(_ parts: [TableDesign.Index.Part]) -> @MainActor () -> Void {
                { self.edit { $0[index: id]?.parts = parts } }
            }
            // One it had comes back as it was. An expression can only be taken out and put back.
            let had = index.start?.parts ?? []
            let columns = design.rows.filter { row in
                (!row.isDropped && !row.column.name.isEmpty) || value.parts.contains { $0.term == .column(row.id) }
            }.map { row in had.first { $0.term == .column(row.id) } ?? .init(.column(row.id)) }
            let expressions = had.filter { if case .expression = $0.term { true } else { false } }
            let all = (columns + expressions).map { part in
                let rest = value.parts.filter { $0.term != part.term }
                let isIn = rest.count != value.parts.count
                return DesignChoice(title: title(part), isPicked: isIn, pick: set(isIn ? rest : value.parts + [part]))
            }
            guard isOrdered(value.method) else { return all }
            return all + value.parts.indices.map { place in
                var parts = value.parts
                parts[place].isDescending.toggle()
                return DesignChoice(
                    title: title(parts[place]), isPicked: value.parts[place].isDescending, group: "Descending", pick: set(parts))
            }
        }
    }

    // MARK: Triggers

    /// A trigger that does nothing yet, for the user to write over: its
    /// statement, and that of its function where it runs one.
    private func newTrigger() -> TableDesign.Trigger.Value {
        let taken = Set(design.triggers.map(\.value.name))
        var name = "new_trigger"
        var count = 1
        while taken.contains(name) {
            count += 1
            name = "new_trigger_\(count)"
        }
        let quote = driver?.dialect.identifier ?? { $0 }
        let schema = driver?.hasSchemas == true ? place.schema.map { quote($0) + "." } ?? "" : ""
        let table = schema + quote(design.table.name.isEmpty ? "table_name" : design.table.name)
        guard capabilities.triggersRunFunctions else {
            return .init(name: name, definition: driver?.template(creatingTrigger: schema + quote(name), on: table) ?? "")
        }
        let function = schema + quote(name)
        return .init(
            name: name,
            definition: "CREATE TRIGGER \(quote(name)) BEFORE INSERT ON \(table)\nFOR EACH ROW EXECUTE FUNCTION \(function)()",
            function: """
                CREATE OR REPLACE FUNCTION \(function)() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    RETURN NEW;
                END;
                $$
                """)
    }

    func addTrigger() {
        guard phase == .ready, !isHalfApplied else { return }
        let trigger = newTrigger()
        edit { pickedTriggers = [$0.addTrigger(trigger)] }
        triggerToEdit = pickedTriggers.first
        if let id = triggerToEdit { functionTemplates[id] = trigger.function }
    }

    private var pickedTriggerRows: [TableDesign.Trigger] { design.triggers.filter { pickedTriggers.contains($0.id) } }
    /// As `keepsSelection`.
    var keepsTriggers: Bool { !pickedTriggerRows.isEmpty && pickedTriggerRows.allSatisfy(\.isDropped) }
    var canEditTriggers: Bool { phase == .ready && !isHalfApplied && !pickedTriggerRows.isEmpty }

    func dropTriggers() {
        guard canEditTriggers else { return }
        let (ids, keeps) = (pickedTriggerRows.map(\.id), keepsTriggers)
        edit { design in ids.forEach { keeps ? design.keepTrigger($0) : design.dropTrigger($0) } }
        pickedTriggers.formIntersection(design.triggers.map(\.id))
    }

    /// A trigger's name is in its statement too, which is what the database
    /// goes by: the two are kept the same, whichever is typed in.
    func rename(trigger id: TableDesign.Trigger.ID, to name: String) {
        guard var value = design[trigger: id], value.name != name else { return }
        value.name = name
        if !name.isEmpty, let dialect = driver?.dialect {
            value.definition = dialect.triggerStatement(value.definition, named: name)
        }
        edit { $0[trigger: id] = value }
    }

    /// Whether saving would write the trigger's statement, or its function's.
    func hasUnsavedDefinition(ofTrigger id: TableDesign.Trigger.ID) -> Bool {
        design.triggers.first { $0.id == id }.map { $0.value.definition != $0.original?.definition ?? "" } ?? false
    }
    func hasUnsavedFunction(ofTrigger id: TableDesign.Trigger.ID) -> Bool {
        design.triggers.first { $0.id == id }.map { $0.value.function != $0.original?.functionDefinition ?? "" } ?? false
    }

    /// Whether the function whose statement shows is the one the trigger
    /// runs; nil while either statement does not say.
    func runsItsFunction(trigger id: TableDesign.Trigger.ID) -> Bool? {
        if functionsSetAside[id] != nil { return false }
        return design[trigger: id].flatMap { runs($0.definition, anyOf: [$0.function]) }
    }

    /// Whether the statement of a trigger has it run a function one of the
    /// others makes; nil where they do not say.
    private func runs(_ trigger: String, anyOf functions: [String]) -> Bool? {
        guard let dialect = driver?.dialect, let run = dialect.functionRun(byTrigger: trigger) else { return nil }
        let made = functions.compactMap(dialect.routineCreated)
        guard !made.isEmpty else { return nil }
        // A schema that is not written is one the server finds by itself.
        return made.contains { $0.name == run.name && ($0.schema == nil || run.schema == nil || $0.schema == run.schema) }
    }

    /// The function of a trigger in the database, while the trigger runs
    /// another: it is only to look at, as saving leaves it alone.
    func isFunctionLocked(ofTrigger id: TableDesign.Trigger.ID) -> Bool {
        functionsSetAside[id] != nil && design.triggers.first { $0.id == id }?.original != nil
    }

    /// Takes the function out of what is saved when the trigger no longer
    /// runs it, and puts it back as it was once it does: a name being typed
    /// is another function's at every key. Of a new trigger, that is only the
    /// template: what was written is the user's to keep.
    private func settleFunction(ofTrigger id: TableDesign.Trigger.ID) {
        guard let trigger = design.triggers.first(where: { $0.id == id }) else { return }
        let aside = functionsSetAside[id]
        let text = aside ?? trigger.value.function
        let known = trigger.original?.functionDefinition
        guard trigger.original == nil ? text == functionTemplates[id] : known != nil,
            let isRun = runs(trigger.value.definition, anyOf: [text, known].compactMap { $0 }), isRun == (aside != nil)
        else { return }
        functionsSetAside[id] = isRun ? nil : text
        design[trigger: id]?.function = isRun ? text : known ?? ""
    }

    /// The name of the function the trigger runs, when the database has no
    /// SQL of it to edit: one built in, written in C or of an extension.
    func fixedFunction(ofTrigger id: TableDesign.Trigger.ID) -> String? {
        guard let trigger = design.triggers.first(where: { $0.id == id }), let original = trigger.original,
            original.functionDefinition == nil, trigger.value.function.isEmpty,
            let function = driver?.dialect.functionRun(byTrigger: trigger.value.definition) ?? original.function
        else { return nil }
        return (function.schema.map { $0 + "." } ?? "") + function.name + "()"
    }

    func definition(ofTrigger id: TableDesign.Trigger.ID) -> Binding<String> {
        Binding(
            get: { self.design[trigger: id]?.definition ?? "" },
            set: { text in
                guard var value = self.design[trigger: id], value.definition != text else { return }
                value.definition = text
                value.name = self.driver?.dialect.triggerName(in: text) ?? ""
                self.edit { $0[trigger: id] = value }
                self.settleFunction(ofTrigger: id)
                self.names.read(for: self.assistance)
            })
    }

    func function(ofTrigger id: TableDesign.Trigger.ID) -> Binding<String> {
        Binding(
            get: {
                // A template that was set aside is still there to write over.
                let template = self.isFunctionLocked(ofTrigger: id) ? nil : self.functionsSetAside[id]
                return template ?? self.design[trigger: id]?.function ?? ""
            },
            set: { text in
                guard !self.isFunctionLocked(ofTrigger: id), self.function(ofTrigger: id).wrappedValue != text else { return }
                self.functionsSetAside[id] = nil
                self.edit { $0[trigger: id]?.function = text }
                // Typed back to the template, it is that again.
                if self.functionTemplates[id] == text { self.settleFunction(ofTrigger: id) }
                self.names.read(for: self.assistance)
            })
    }

    /// `NEW` and `OLD` have the columns as they are designed: saving changes
    /// those along with the trigger.
    var triggerNames: SQLCompletion.Names {
        var names = names.known
        names.triggerColumns = design.rows.filter { !$0.isDropped && !$0.column.name.isEmpty }.map {
            CatalogNode(name: $0.column.name, kind: "column", detail: $0.column.type)
        }
        return names
    }

    // MARK: Comment and options

    var comment: Binding<String> {
        Binding(
            get: { self.design.comment },
            set: { text in
                guard self.design.comment != text else { return }
                self.edit { $0.comment = text }
            })
    }

    /// An option of the table as its page shows it.
    struct TableOption: Identifiable, Equatable {
        var id: String
        var label: String
        /// What the server has for it; another may be typed.
        var names: [String]
    }

    /// What the server says a table can have, then what else this one has.
    var tableOptions: [TableOption] {
        let known = choices.tableOptions.map { TableOption(id: $0.id, label: $0.label, names: $0.values.map(\.name)) }
        let others = design.options.filter { option in !known.contains { $0.id == option.id } }
        return known + others.map { TableOption(id: $0.id, label: $0.label, names: []) }
    }

    /// Picking one may set another along with it, as a collation does its character set.
    func option(_ option: TableOption) -> Binding<String> {
        Binding(
            get: { self.design.options.first { $0.id == option.id }?.value ?? "" },
            set: { value in
                guard self.design.options.first(where: { $0.id == option.id })?.value ?? "" != value else { return }
                let all = self.choices.tableOptions
                let sets = all.first { $0.id == option.id }?.values.first { $0.name == value }?.sets ?? [:]
                self.edit { design in
                    design.setOption(.init(id: option.id, label: option.label, value: value))
                    for other in all {
                        guard let value = sets[other.id] else { continue }
                        design.setOption(.init(id: other.id, label: other.label, value: value))
                    }
                }
            })
    }

    // MARK: The grid's cells

    /// Whether NOT NULL goes without saying.
    func isNeverNull(_ row: TableDesign.Row) -> Bool {
        design.key.contains(row.id) || row.column.generation?.isCounter == true
    }

    func text(in field: TableDesignField, of column: TableDescription.Column) -> String {
        let parts = capabilities.parts(of: column.type)
        return switch field {
        case .name: column.name
        case .type: parts.name
        case .length: parts.length.map(String.init) ?? ""
        case .decimals: parts.decimals.map(String.init) ?? ""
        case .defaultValue: column.defaultValue ?? ""
        case .comment: column.comment ?? ""
        case .notNull, .key: ""
        }
    }

    func canType(in field: TableDesignField, of row: TableDesign.Row) -> Bool {
        guard !row.isDropped, !isHalfApplied else { return false }
        let parts = capabilities.parts(of: row.column.type)
        return switch field {
        case .name, .type, .comment: true
        case .length: capabilities.takesLength(parts)
        case .decimals: capabilities.takesDecimals(parts)
        case .defaultValue: row.column.generation == nil
        case .notNull, .key: false
        }
    }

    /// Takes what is typed in a cell, letter by letter. `start` is the column
    /// as it was when the typing began: a type half typed says nothing of its
    /// length.
    func type(
        _ text: String, in field: TableDesignField, of id: TableDesign.Row.ID, from start: TableDescription.Column
    ) {
        guard let row = design.rows.first(where: { $0.id == id }) else { return }
        var column = row.column
        var parts = capabilities.parts(of: start.type)
        let number = Int(text.trimmingCharacters(in: .whitespaces))
        switch field {
        case .name: column.name = text
        case .defaultValue: column.defaultValue = text.isEmpty ? nil : text
        case .comment: column.comment = text.isEmpty ? nil : text
        case .type: parts = capabilities.parts(parts, renamed: text)
        case .length:
            guard number != nil || text.isEmpty else { return }
            parts.length = number
            if number == nil { parts.decimals = nil }
        case .decimals:
            guard number != nil || text.isEmpty else { return }
            parts.decimals = number
        case .notNull, .key: return
        }
        if [.type, .length, .decimals].contains(field) {
            // Written another way, a type is still the one it was.
            let old = row.original?.type
            column.type = old.map { capabilities.parts(of: $0) == parts } == true ? old! : parts.type
            // What went with the type it had goes with it, and comes back with it.
            let isSame = capabilities.parts(of: start.type) == parts
            column.collation = isSame || capabilities.collatedTypes.contains(parts.base) ? start.collation : nil
            if !isSame, start.onUpdate != nil {
                column.onUpdate = capabilities.onUpdateTypes.contains(parts.base) ? now(for: column.type) : nil
            } else {
                column.onUpdate = start.onUpdate
            }
        }
        guard column != row.column else { return }
        edit { $0[id] = column }
    }

    // MARK: The strip under the grid

    func binding<Value>(
        _ id: TableDesign.Row.ID, _ path: WritableKeyPath<TableDescription.Column, Value>, else none: Value
    ) -> Binding<Value> {
        Binding(
            get: { self.design[id]?[keyPath: path] ?? none },
            set: { value in self.edit { $0[id]?[keyPath: path] = value } })
    }

    /// For something a column may not have: no text is none of it.
    func text(
        _ id: TableDesign.Row.ID, _ path: WritableKeyPath<TableDescription.Column, String?>
    ) -> Binding<String> {
        let value = binding(id, path, else: nil)
        return Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    func source(_ id: TableDesign.Row.ID) -> Binding<ColumnSource> {
        Binding(
            get: { ColumnSource(self.design[id]?.generation) },
            set: { source in
                self.edit {
                    guard var column = $0[id] else { return }
                    column.generation = source.generation(expression: column.generation?.expression ?? "")
                    if column.generation != nil {
                        column.defaultValue = nil
                        column.onUpdate = nil
                    }
                    $0[id] = column
                }
            })
    }

    func expression(_ id: TableDesign.Row.ID) -> Binding<String> {
        Binding(
            get: { self.design[id]?.generation?.expression ?? "" },
            set: { text in
                self.edit {
                    if case .expression(_, let isStored)? = $0[id]?.generation {
                        $0[id]?.generation = .expression(text, isStored: isStored)
                    }
                }
            })
    }

    /// What a column of its type can be here, and what it is already.
    func sources(_ id: TableDesign.Row.ID) -> [ColumnSource] {
        guard let column = design[id] else { return [] }
        let base = capabilities.parts(of: column.type).base
        let current = ColumnSource(column.generation)
        return ColumnSource.allCases.filter { source in
            if source == current { return true }
            return switch source {
            case .plain, .stored: true
            case .virtual: choices.computesOnRead
            case .identityAlways: capabilities.hasIdentityAlways && capabilities.identityTypes.contains(base)
            case .identityByDefault: capabilities.identityTypes.contains(base)
            case .autoIncrement: capabilities.autoIncrementTypes.contains(base)
            }
        }
    }

    func hasCollation(_ column: TableDescription.Column) -> Bool {
        column.collation != nil || capabilities.collatedTypes.contains(capabilities.parts(of: column.type).base)
    }

    /// The collation by the name it has in the list; what is not in it is SQL.
    func collation(_ id: TableDesign.Row.ID) -> Binding<String> {
        Binding(
            get: {
                guard let sql = self.design[id]?.collation else { return "" }
                return self.choices.collations.first { $0.sql == sql }?.name ?? sql
            },
            set: { name in
                let sql = self.choices.collations.first { $0.name == name }?.sql ?? name
                guard self.design[id]?.collation ?? "" != sql else { return }
                self.edit { $0[id]?.collation = sql.isEmpty ? nil : sql }
            })
    }

    func canUpdateToNow(_ column: TableDescription.Column) -> Bool {
        column.generation == nil
            && (column.onUpdate != nil || capabilities.onUpdateTypes.contains(capabilities.parts(of: column.type).base))
    }

    /// Whether an update sets the column to the current time.
    func updatesToNow(_ id: TableDesign.Row.ID) -> Binding<Bool> {
        Binding(
            get: { self.design[id]?.onUpdate != nil },
            set: { isOn in
                guard let row = self.design.rows.first(where: { $0.id == id }) else { return }
                let now = row.original?.type == row.column.type ? row.original?.onUpdate : nil
                self.edit { $0[id]?.onUpdate = isOn ? now ?? self.now(for: row.column.type) : nil }
            })
    }

    /// The current time, to as many decimals of a second as the type has:
    /// MySQL takes no other.
    private func now(for type: String) -> String {
        "CURRENT_TIMESTAMP" + (capabilities.parts(of: type).length.map { "(\($0))" } ?? "")
    }

    // MARK: Applying

    /// The draft, when every type in it says as much as this database needs.
    private func draft() throws -> TableDraft {
        let draft = try design.draft()
        for row in design.rows where !row.isDropped {
            let parts = capabilities.parts(of: row.column.type)
            guard parts.length == nil, !parts.isMax, capabilities.typesNeedingLength.contains(parts.base) else { continue }
            throw DatabaseError(kind: .query, message: "The column \(row.column.name) needs a length: it is \(parts.name).")
        }
        return draft
    }

    /// The statements so far, or why there are none.
    var preview: (sql: String, note: String?) {
        guard isEdited, let driver else { return ("", "Nothing has been changed.") }
        do {
            let sql = try driver.script(for: draft()).sql
            return (sql, sql.isEmpty ? "These edits come to no change in the database." : nil)
        } catch {
            return ("", ConnectionStore.describe(error))
        }
    }

    /// Shows the statements the edits come to. Nothing runs until the user
    /// says so there.
    func review() {
        guard canReview, let driver, let store else { return NSSound.beep() }
        mark = nil
        let script: TableScript
        do {
            script = try driver.script(for: draft())
        } catch {
            problem = ConnectionStore.describe(error)
            return
        }
        guard !script.statements.isEmpty else {
            problem = "These edits come to no change in the database."
            return
        }
        let (place, original, made) = (place, design.original, design.table)
        let review = TableDesignReview(
            name: name, place: whereItIs, isNew: isNew, script: script, warnings: design.warnings + script.warnings,
            dialect: driver.dialect)
        review.perform = { [unowned review] willSend in
            try await store.change(
                place.connection, database: place.database, sql: script.sql, willSend: willSend,
                check: { connection in
                    guard let original else {
                        let table = CatalogObject(kind: .table, schema: place.schema, name: made.name)
                        guard let warning = try await connection.warning(creating: table) else { return }
                        guard await review.goesOn(despite: warning) else { throw CancellationError() }
                        return
                    }
                    guard try await connection.describe(place.object) == original else { throw TableDesignReview.Outdated() }
                })
        }
        let done = isNew ? "The table was created." : "The changes were saved to the database."
        review.onApplied = { [weak self] in
            self?.place.table = made.name
            self?.load(afterApplying: done)
        }
        review.onHalfApplied = { [weak self] in self?.isHalfApplied = true }
        review.onFailed = { [weak self] in self?.show($0, of: script) }
        onReview(review)
    }

    /// Marks where the database points, and shows the trigger it is in.
    /// Other statements are made from fields, with no text to mark.
    private func show(_ error: DatabaseError, of script: TableScript) {
        guard let place = error.position.flatMap(script.statement) else { return }
        let statement = script.statements[place.index]
        for trigger in design.triggers where !trigger.isDropped {
            // As the scripts send them.
            guard let text = [trigger.value.definition, trigger.value.function].first(where: {
                [$0, $0.withoutLastSemicolon].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == statement }
            }), let range = QueryText.mark(place.position, of: statement, in: text) else { continue }
            page = .triggers
            pickedTriggers = [trigger.id]
            mark = .init(text: text, range: range, message: error.message)
            return
        }
    }
}

extension Array where Element: Equatable {
    /// Without the element, or with it at the end.
    fileprivate func toggling(_ element: Element) -> [Element] {
        contains(element) ? filter { $0 != element } : self + [element]
    }
}

/// Whether the database makes a column's value, as the designer's menu lists it.
enum ColumnSource: String, CaseIterable {
    case plain = "No"
    case identityAlways = "Identity (always)"
    case identityByDefault = "Identity (can be overridden)"
    case autoIncrement = "Auto increment"
    case stored = "Computed (stored)"
    case virtual = "Computed (on read)"

    init(_ generation: TableDescription.Column.Generation?) {
        self =
            switch generation {
            case nil: .plain
            case .identity(let always)?: always ? .identityAlways : .identityByDefault
            case .autoIncrement?: .autoIncrement
            case .expression(_, let isStored)?: isStored ? .stored : .virtual
            }
    }

    func generation(expression: String) -> TableDescription.Column.Generation? {
        switch self {
        case .plain: nil
        case .identityAlways: .identity(always: true)
        case .identityByDefault: .identity(always: false)
        case .autoIncrement: .autoIncrement
        case .stored: .expression(expression, isStored: true)
        case .virtual: .expression(expression, isStored: false)
        }
    }
}

extension TableDescription.Column.Generation {
    /// Nil for one that is not computed.
    fileprivate var expression: String? { if case .expression(let text, _) = self { text } else { nil } }
    /// Whether it leaves no room for NULL.
    var isCounter: Bool { expression == nil }
}

/// A tab that designs one table: its columns, indexes, keys, constraints,
/// triggers, comment and options.
@MainActor
final class TableDesignPane: NSObject, ReviewedPane {
    static let kind = "design"

    let model: TableDesignModel
    private let padded = PaddedView()
    private let hosting: NSHostingView<TableDesignView>

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(place: TablePlace, connections: ConnectionStore?, appearance: Appearance) {
        model = TableDesignModel(place: place, store: connections)
        hosting = NSHostingView(rootView: TableDesignView(model: model))
        hosting.sizingOptions = []
        super.init()
        model.onChange = { [weak self] in self?.onTitleChange?() }
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
    }

    /// A designer tab as it was saved. Edits are not: it reads its table again.
    convenience init?(settings: [String: String], connections: ConnectionStore?, appearance: Appearance) {
        guard let connection = settings["connection"] else { return nil }
        self.init(
            place: TablePlace(
                connection: connection, database: settings["database"], schema: settings["schema"], table: settings["table"]),
            connections: connections, appearance: appearance)
    }

    var view: NSView { padded }
    var keyView: NSView { hosting }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    /// A dot before it while there is something to apply, as in a query tab.
    var title: String { (model.isEdited ? "• " : "") + model.name }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        var settings = ["connection": model.place.connection]
        settings["database"] = model.place.database
        settings["schema"] = model.place.schema
        settings["table"] = model.place.table
        return settings
    }

    var editedName: String { model.name }
    var hasUnappliedEdits: Bool { model.isEdited }
    var onReview: (TableDesignReview) -> Void {
        get { model.onReview }
        set { model.onReview = newValue }
    }
    func review() { model.review() }
    func isOn(_ connection: String, database: String?) -> Bool { model.isOn(connection, database: database) }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.font
        model.text = NSColor(hex: appearance.textHex) ?? .textColor
        model.background = appearance.backgroundColor
        model.sqlColors = EditorColors(appearance)
        model.assistance = EditorAssistance(appearance)
    }

    func viewDidAttach() { model.loadIfNeeded() }
    func terminate() {}
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}
