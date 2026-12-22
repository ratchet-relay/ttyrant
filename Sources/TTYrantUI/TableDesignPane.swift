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

    private(set) var place: TablePlace
    private(set) var phase: Phase
    var design: TableDesign {
        didSet { if design != oldValue { onChange() } }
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
    /// How much of the height the grid has; the SQL under it has the rest.
    @ObservationIgnored var gridShare: CGFloat = 0.5
    /// What the server has for columns; until it is read, nothing is ruled out.
    private(set) var choices = ColumnChoices()
    @ObservationIgnored private var hasAskedForChoices = false
    /// Why the review could not be shown, until something is edited.
    private(set) var problem: String?

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var text = NSColor.textColor
    var background = NSColor.black
    var sqlColors = SQLColors(Appearance())

    @ObservationIgnored private weak var store: ConnectionStore?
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

    /// Reads the table as it is now; what was edited is forgotten.
    func load() {
        guard place.table != nil, phase != .loading else { return }
        phase = .loading
        problem = nil
        let (place, store) = (place, store)
        Task { [weak self] in
            do {
                guard let store else { throw DatabaseError(kind: .connection, message: "The connection is no longer there.") }
                let read = try await store.readForDesign(place.connection, database: place.database, table: place.object)
                guard let self, let description = read.description else { return }
                choices = read.choices ?? choices
                show(description)
            } catch {
                self?.phase = .failed(ConnectionStore.describe(error))
                self?.onChange()
            }
        }
    }

    private func show(_ description: TableDescription) {
        design = TableDesign(editing: place.object, description)
        isHalfApplied = false
        selection = []
        phase = .ready
        onChange()
    }

    /// Back to what the database has, once the user agrees to lose the edits.
    func reload() {
        guard phase != .loading else { return }
        if isEdited, !confirm("Discard the changes to “\(name)”?", "Discard") { return }
        if place.table == nil {
            design = TableDesign(creating: place.object)
            selection = []
            problem = nil
        } else {
            load()
        }
    }

    // MARK: Editing

    func edit(_ change: (inout TableDesign) -> Void) {
        problem = nil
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
            case .identityAlways, .identityByDefault: capabilities.identityTypes.contains(base)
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
            guard parts.length == nil, capabilities.typesNeedingLength.contains(parts.base) else { continue }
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
            name: name, place: whereItIs, isNew: isNew, script: script, warnings: design.warnings)
        review.perform = { willSend in
            try await store.change(
                place.connection, database: place.database, sql: script.sql, willSend: willSend,
                check: { connection in
                    guard let original else { return }
                    guard try await connection.describe(place.object) == original else { throw TableDesignReview.Outdated() }
                })
        }
        review.onApplied = { [weak self] in
            self?.place.table = made.name
            self?.load()
        }
        review.onHalfApplied = { [weak self] in self?.isHalfApplied = true }
        onReview(review)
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

/// A tab that designs one table: its columns and its primary key.
@MainActor
final class TableDesignPane: NSObject, Pane {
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

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.font
        model.text = NSColor(hex: appearance.textHex) ?? .textColor
        model.background = appearance.backgroundColor
        model.sqlColors = SQLColors(appearance)
    }

    func viewDidAttach() { model.loadIfNeeded() }
    func terminate() {}
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}
