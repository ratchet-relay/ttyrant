/// A table as the user wants it, beside the table as it is: what a designer
/// edits, and what `DatabaseDriver.script(for:)` turns into statements.
///
/// Every part remembers what it was, so a new name is a rename and not a
/// drop and an add. Every column is called by its new name everywhere:
/// `renameColumn` sees to that for keys and indexes. Expressions, being SQL,
/// are not rewritten.
///
/// The order of the parts says nothing: columns are added at the end.
public struct TableDraft: Equatable, Sendable {
    public struct Item<Value: Equatable & Sendable>: Equatable, Sendable {
        /// What it was in the database; nil for one that is new.
        public let original: Value?
        /// What it is to be. A part's `definition` is what the database said
        /// of it before the edit, and counts only for a trigger, which is
        /// nothing else: elsewhere the other fields say what is wanted.
        public var value: Value

        /// A new one.
        public init(_ value: Value) {
            original = nil
            self.value = value
        }

        fileprivate init(existing value: Value) {
            original = value
            self.value = value
        }
    }

    public let table: CatalogObject
    /// Nil for a table that is to be made.
    public let original: TableDescription?

    public var columns: [Item<TableDescription.Column>] = []
    public var primaryKey: Item<TableDescription.Key>?
    public var uniqueConstraints: [Item<TableDescription.Key>] = []
    public var checks: [Item<TableDescription.Check>] = []
    public var foreignKeys: [Item<TableDescription.ForeignKey>] = []
    /// An index that enforces a primary key or a unique constraint follows
    /// it, whatever is done to the index here.
    public var indexes: [Item<TableDescription.Index>] = []
    public var triggers: [Item<TableDescription.Trigger>] = []
    public var comment: String?
    public var options: [TableDescription.Option] = []

    /// A new table.
    public init(creating table: CatalogObject) {
        self.table = table
        original = nil
    }

    /// A table that is there, not yet changed.
    public init(editing table: CatalogObject, _ description: TableDescription) {
        self.table = table
        original = description
        columns = description.columns.map { Item(existing: $0) }
        primaryKey = description.primaryKey.map { Item(existing: $0) }
        uniqueConstraints = description.uniqueConstraints.map { Item(existing: $0) }
        checks = description.checks.map { Item(existing: $0) }
        foreignKeys = description.foreignKeys.map { Item(existing: $0) }
        indexes = description.indexes.map { Item(existing: $0) }
        triggers = description.triggers.map { Item(existing: $0) }
        comment = description.comment
        options = description.options
    }

    /// Renames a column, also in the keys and indexes it is part of. To a
    /// name no other column has at the time, or those would then name both.
    public mutating func renameColumn(at place: Int, to name: String) {
        let names = [columns[place].value.name: name]
        columns[place].value.name = name
        primaryKey?.value.renameColumns(names, in: table)
        for place in uniqueConstraints.indices { uniqueConstraints[place].value.renameColumns(names, in: table) }
        for place in foreignKeys.indices { foreignKeys[place].value.renameColumns(names, in: table) }
        for place in indexes.indices { indexes[place].value.renameColumns(names, in: table) }
    }
}

/// The statements that make a table what a draft says.
public struct TableScript: Equatable, Sendable {
    /// In order, without the semicolons that end them. Empty when there is
    /// nothing to change.
    public var statements: [String]
    /// Whether they are done all or not at all. Where they are not, one that
    /// fails leaves the ones before it done.
    public var isAtomic: Bool
    /// What starts the transaction of an atomic one: the dialect's `transactionStart`. Empty for a single statement, which is all or
    /// nothing by itself, where one before it is not possible.
    public var start: String
    /// What ends each statement. A server that takes a script in batches and goes on after an error needs each to
    /// be one of its own, so that nothing after a failed one is sent, the `COMMIT` least of all.
    public var end: String
    /// What the user should know before it runs, a sentence for each.
    public var warnings: [String]

    public init(statements: [String], isAtomic: Bool, start: String = "BEGIN", end: String = ";\n", warnings: [String] = []) {
        self.warnings = warnings
        self.statements = statements
        self.isAtomic = isAtomic
        self.start = start
        self.end = end
    }

    /// The whole of it, to read and to run: in a transaction where it is
    /// atomic. When that fails, the transaction is still to be rolled back.
    public var sql: String {
        guard !statements.isEmpty else { return "" }
        return (opening.map { [$0] + statements + ["COMMIT"] } ?? statements).map { $0 + end }.joined()
    }

    /// The statement before the first of them, if there is one.
    var opening: String? { isAtomic && !start.isEmpty ? start : nil }
}

// MARK: - What changed

/// A named part of a table, as the comparison below sees it.
public protocol TablePart: Equatable, Sendable {
    var name: String { get set }
    /// Calls the table's own columns by other names, by the old ones.
    mutating func renameColumns(_ names: [String: String], in table: CatalogObject)
    /// Without what the database only says of it and nobody edits.
    var compared: Self { get }
}

extension TableDescription.Column: TablePart {
    public mutating func renameColumns(_ names: [String: String], in table: CatalogObject) {
        name = names[name] ?? name
    }
    public var compared: Self {
        var part = self
        part.defaultName = nil
        return part
    }
}

extension TableDescription.Key: TablePart {
    public mutating func renameColumns(_ names: [String: String], in table: CatalogObject) {
        columns = columns.map { names[$0] ?? $0 }
    }
    public var compared: Self {
        var part = self
        part.definition = nil
        return part
    }
}

extension TableDescription.Check: TablePart {
    public mutating func renameColumns(_ names: [String: String], in table: CatalogObject) {}
    public var compared: Self {
        var part = self
        part.definition = nil
        return part
    }
}

extension TableDescription.ForeignKey: TablePart {
    public mutating func renameColumns(_ names: [String: String], in table: CatalogObject) {
        columns = columns.map { names[$0] ?? $0 }
        if points(at: table) { referencedColumns = referencedColumns.map { names[$0] ?? $0 } }
    }
    func points(at table: CatalogObject) -> Bool {
        referencedTable == table.name
            && (referencedSchema == nil || table.schema == nil || referencedSchema == table.schema)
    }
    public var compared: Self {
        var part = self
        part.definition = nil
        return part
    }
}

extension TableDescription.Index: TablePart {
    public mutating func renameColumns(_ names: [String: String], in table: CatalogObject) {
        for place in parts.indices {
            if case .column(let column) = parts[place].term { parts[place].term = .column(names[column] ?? column) }
        }
        includedColumns = includedColumns.map { names[$0] ?? $0 }
    }
    public var compared: Self {
        var part = self
        part.definition = nil
        return part
    }
}

extension TableDescription.Trigger: TablePart {
    public mutating func renameColumns(_ names: [String: String], in table: CatalogObject) {}
    public var compared: Self {
        var part = self
        part.function = nil
        part.functionUsers = []
        return part
    }
}

/// What a draft changes, part by part: what every driver starts from.
public struct TableChanges: Sendable {
    public struct Change<Part: TablePart>: Sendable {
        /// As it is, but with the table's columns called by their new names.
        /// For a column, its own name is the old one.
        public var old: Part
        public var new: Part

        package init(old: Part, new: Part) {
            self.old = old
            self.new = new
        }

        public var isRenamed: Bool { old.name != new.name }
        /// Whether these differ in more than what `ignoring` makes the same.
        public func differs(ignoring: (inout Part) -> Void) -> Bool {
            var (old, new) = (old.compared, new.compared)
            new.name = old.name
            ignoring(&old)
            ignoring(&new)
            return old != new
        }
    }

    public struct List<Part: TablePart>: Sendable {
        public var dropped: [Part] = []
        public var changed: [Change<Part>] = []
        public var added: [Part] = []

        init(_ originals: [Part], _ items: [TableDraft.Item<Part>], rename: (inout Part) -> Void) {
            let kept = Set(items.compactMap { $0.original?.name })
            dropped = originals.filter { !kept.contains($0.name) }
            for item in items {
                guard var old = item.original else {
                    added.append(item.value)
                    continue
                }
                rename(&old)
                if old.compared != item.value.compared { changed.append(Change(old: old, new: item.value)) }
            }
        }
    }

    /// The new names of renamed columns, by the old.
    public private(set) var columnNames: [String: String] = [:]
    public private(set) var columns: List<TableDescription.Column>
    /// At most one of each.
    public private(set) var primaryKey: List<TableDescription.Key>
    public private(set) var uniqueConstraints: List<TableDescription.Key>
    public private(set) var checks: List<TableDescription.Check>
    public private(set) var foreignKeys: List<TableDescription.ForeignKey>
    /// Not those of the primary key and the unique constraints. One with a
    /// `constraint` enforces another kind, such as PostgreSQL's `EXCLUDE`.
    public private(set) var indexes: List<TableDescription.Index>
    public private(set) var triggers: List<TableDescription.Trigger>
    public private(set) var isCommentChanged: Bool
    /// Those with a new value.
    public private(set) var options: [TableDescription.Option]
    /// Every index there was, with the columns called by their new names.
    private var originalIndexes: [TableDescription.Index]

    /// Throws when a key or an index names a column the draft does not have:
    /// a database may quietly drop it along with the column.
    public init(_ draft: TableDraft) throws {
        let table = draft.table
        let original = draft.original ?? TableDescription(columns: [])
        var names: [String: String] = [:]
        for item in draft.columns {
            if let old = item.original?.name, old != item.value.name { names[old] = item.value.name }
        }
        columnNames = names
        func rename<Part: TablePart>(_ part: inout Part) { part.renameColumns(names, in: table) }

        // These are never null, whether or not that is said.
        let key = Set(draft.primaryKey?.value.columns ?? [])
        let columns = draft.columns.map { item in
            var item = item
            switch item.value.generation {
            case .identity?, .autoIncrement?: item.value.isNullable = false
            case .expression?, nil: if key.contains(item.value.name) { item.value.isNullable = false }
            }
            return item
        }
        self.columns = List(original.columns, columns) { _ in }
        primaryKey = List([original.primaryKey].compactMap { $0 }, [draft.primaryKey].compactMap { $0 }, rename: rename)
        uniqueConstraints = List(original.uniqueConstraints, draft.uniqueConstraints, rename: rename)
        checks = List(original.checks, draft.checks, rename: rename)
        foreignKeys = List(original.foreignKeys, draft.foreignKeys, rename: rename)
        triggers = List(original.triggers, draft.triggers, rename: rename)

        let keys = Set((original.uniqueConstraints + [original.primaryKey].compactMap { $0 }).map(\.name))
        func followsKey(_ index: TableDescription.Index?) -> Bool { index?.constraint.map(keys.contains) ?? false }
        indexes = List(
            original.indexes.filter { !followsKey($0) }, draft.indexes.filter { !followsKey($0.original) }, rename: rename)
        originalIndexes = original.indexes.map { index in
            var index = index
            rename(&index)
            return index
        }

        isCommentChanged = original.comment != draft.comment
        options = draft.options.filter { !original.options.contains($0) }

        try checkReferences(draft)
    }

    /// The index that enforces a key there already is.
    public func index(enforcing key: TableDescription.Key) -> TableDescription.Index? {
        originalIndexes.first { $0.constraint == key.name }
    }

    private func checkReferences(_ draft: TableDraft) throws {
        // Not by case, which one database minds and another does not.
        let columns = Set(draft.columns.map { $0.value.name.lowercased() })
        func check(_ what: String, _ name: String, _ used: [String]) throws {
            if let missing = used.first(where: { !columns.contains($0.lowercased()) }) {
                throw DatabaseError(
                    kind: .query,
                    message: "The \(what)\(name.isEmpty ? "" : " \(name)") uses the column \(missing), which the table does not have.")
            }
        }
        // One the description lacks too is the server's own, such as `$node_id` of a graph table.
        let known = Set(draft.original?.columns.map(\.name) ?? [])
        func check(_ what: String, _ name: String, _ used: [String], whichHad before: [String]?) throws {
            let hidden = before?.filter { !known.contains($0) } ?? []
            try check(what, name, used.filter { !hidden.contains($0) })
        }
        if let key = draft.primaryKey { try check("primary key", "", key.value.columns, whichHad: key.original?.columns) }
        for key in draft.uniqueConstraints { try check("unique constraint", key.value.name, key.value.columns, whichHad: key.original?.columns) }
        for key in draft.foreignKeys.map(\.value) {
            try check("foreign key", key.name, key.columns)
            if key.points(at: draft.table) { try check("foreign key", key.name, key.referencedColumns) }
        }
        // The index of a key that is changed or gone is made anew or goes too.
        let replaced = Set(
            (primaryKey.dropped + uniqueConstraints.dropped + (primaryKey.changed + uniqueConstraints.changed).map(\.old))
                .map(\.name))
        for index in draft.indexes where !(index.original?.constraint.map(replaced.contains) ?? false) {
            let parts = index.value.parts.compactMap { if case .column(let column) = $0.term { column } else { nil } }
            try check("index", index.value.name, parts)
            try check("index", index.value.name, index.value.includedColumns, whichHad: index.original?.includedColumns)
        }
    }

    /// An order to rename in, one at a time, in which no name is taken when
    /// its turn comes: names that trade places go by way of a third.
    /// `ignoringCase` where the server may take `name` and `Name` for the same.
    public static func renames(_ pairs: [(old: String, new: String)], ignoringCase: Bool = false) -> [(old: String, new: String)] {
        func key(_ name: String) -> String { ignoringCase ? name.lowercased() : name }
        var waiting = pairs
        var steps: [(old: String, new: String)] = []
        while !waiting.isEmpty {
            // Its own old name is not in the way of one that only changes in case.
            let free = waiting.indices.first { place in
                !waiting.indices.contains { $0 != place && key(waiting[$0].old) == key(waiting[place].new) }
            }
            if let free {
                steps.append(waiting.remove(at: free))
            } else {
                let between = "ttyrant_rename_\(steps.count)"
                steps.append((waiting[0].old, between))
                waiting[0].old = between
            }
        }
        return steps
    }
}
