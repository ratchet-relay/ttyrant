/// A table's columns, keys, constraints, indexes, triggers, comment and
/// options as they are being edited, one row for each column. `draft()` says what they come to. Unlike `TableDraft` it can
/// be halfway: a name half typed, two columns of one name.
public struct TableDesign: Equatable, Sendable {
    public struct Row: Equatable, Sendable, Identifiable {
        /// The same for as long as the design lasts, whatever the column is called.
        public let id: Int
        /// The column in the database; nil for a new one.
        public let original: TableDescription.Column?
        public var column: TableDescription.Column
        /// Whether a column the database has is to go.
        public fileprivate(set) var isDropped = false
    }

    /// A foreign key as it is being edited. It holds the table's own columns
    /// by their rows, so it follows them to a new name.
    public struct ForeignKey: Equatable, Sendable, Identifiable {
        /// What a key points at.
        public enum Reference: Equatable, Sendable {
            /// The table being designed.
            case itself([Row.ID])
            case table(schema: String?, name: String, columns: [String])
        }

        public struct Value: Equatable, Sendable {
            /// Blank for a new one the server is to name.
            public var name = ""
            public var columns: [Row.ID] = []
            /// Nil until a table is picked.
            public var reference: Reference?
            public var onDelete = "NO ACTION"
            public var onUpdate = "NO ACTION"

            public init(
                name: String = "", columns: [Row.ID] = [], reference: Reference? = nil, onDelete: String = "NO ACTION",
                onUpdate: String = "NO ACTION"
            ) {
                self.name = name
                self.columns = columns
                self.reference = reference
                self.onDelete = onDelete
                self.onUpdate = onUpdate
            }
        }

        public let id: Int
        /// The key in the database; nil for a new one.
        public let original: TableDescription.ForeignKey?
        /// What `value` was before any edit.
        fileprivate let start: Value?
        public fileprivate(set) var value: Value
        /// Whether the user dropped it. One may also go with a column: see `isGone`.
        public fileprivate(set) var isDropped = false

        fileprivate var isChanged: Bool { value != start }
        fileprivate var label: String { value.name.isBlank ? "The new foreign key" : "The foreign key \(value.name)" }
    }

    /// A unique or check constraint as it is being edited. A unique one holds
    /// its columns as a foreign key does; a check is SQL, and follows nothing.
    public struct Constraint: Equatable, Sendable, Identifiable {
        public enum Kind: String, CaseIterable, Sendable {
            case unique = "Unique"
            case check = "Check"
        }

        public struct Value: Equatable, Sendable {
            /// Blank for a new one the server is to name.
            public var name: String
            /// Can be changed only while the constraint is not made.
            public var kind: Kind
            /// Of a unique constraint.
            public var columns: [Row.ID]
            /// Of a check.
            public var expression: String

            public init(name: String = "", kind: Kind = .unique, columns: [Row.ID] = [], expression: String = "") {
                self.name = name
                self.kind = kind
                self.columns = columns
                self.expression = expression
            }
        }

        fileprivate enum Original: Equatable {
            case unique(TableDescription.Key)
            case check(TableDescription.Check)
        }

        public let id: Int
        fileprivate let original: Original?
        /// What `value` was before any edit.
        fileprivate let start: Value?
        public fileprivate(set) var value: Value
        /// Whether the user dropped it. One may also go with a column: see `isGone`.
        public fileprivate(set) var isDropped = false

        /// Whether the database does not have it yet.
        public var isNew: Bool { original == nil }
        fileprivate var isChanged: Bool { value != start }
        fileprivate var label: String {
            let kind = value.kind == .unique ? "unique constraint" : "check"
            return value.name.isBlank ? "The new \(kind)" : "The \(kind) \(value.name)"
        }
    }

    /// An index as it is being edited. It holds its columns as a foreign key
    /// does. Not one of a primary key or a unique constraint, which follows that.
    public struct Index: Equatable, Sendable, Identifiable {
        /// One thing it is ordered by.
        public struct Part: Equatable, Sendable {
            public enum Term: Equatable, Sendable {
                case column(Row.ID)
                /// SQL, which follows nothing.
                case expression(String)
            }

            public var term: Term
            public var isDescending: Bool
            /// As `TableDescription.Index.Part.prefixLength`.
            public var prefixLength: Int?

            public init(_ term: Term, isDescending: Bool = false, prefixLength: Int? = nil) {
                self.term = term
                self.isDescending = isDescending
                self.prefixLength = prefixLength
            }
        }

        public struct Value: Equatable, Sendable {
            /// Blank for a new one the server is to name.
            public var name: String
            public var parts: [Part]
            public var isUnique: Bool
            public var method: String

            public init(name: String = "", parts: [Part] = [], isUnique: Bool = false, method: String = "btree") {
                self.name = name
                self.parts = parts
                self.isUnique = isUnique
                self.method = method
            }
        }

        public let id: Int
        /// The index in the database; nil for a new one. What it has that
        /// `value` does not say, such as a condition, it keeps.
        public let original: TableDescription.Index?
        /// What `value` was before any edit.
        public let start: Value?
        public fileprivate(set) var value: Value
        /// The columns it only includes.
        public let included: [Row.ID]
        /// Whether the user dropped it. One may also go with a column: see `isGone`.
        public fileprivate(set) var isDropped = false

        /// Whether it enforces a constraint of another kind, such as
        /// PostgreSQL's `EXCLUDE`: it can be dropped, but not changed.
        public var isForConstraint: Bool { original?.constraint != nil }
        fileprivate var isChanged: Bool { value != start }
        fileprivate var label: String { value.name.isBlank ? "The new index" : "The index \(value.name)" }
        fileprivate var expressions: [String] {
            value.parts.compactMap { if case .expression(let text) = $0.term { text } else { nil } }
                + [original?.predicate].compactMap { $0 }
        }
    }

    /// A trigger as it is being edited. It is its statement and little else:
    /// nothing in it follows a column to a new name.
    public struct Trigger: Equatable, Sendable, Identifiable {
        public struct Value: Equatable, Sendable {
            public var name: String
            /// Its `CREATE TRIGGER` statement.
            public var definition: String
            /// The statement that makes the function it runs, where a trigger
            /// runs one; blank to leave whatever function it names alone.
            public var function: String
            public var isEnabled: Bool
            /// Blank for none.
            public var comment: String

            public init(
                name: String = "", definition: String = "", function: String = "", isEnabled: Bool = true, comment: String = ""
            ) {
                self.name = name
                self.definition = definition
                self.function = function
                self.isEnabled = isEnabled
                self.comment = comment
            }
        }

        public let id: Int
        /// The trigger in the database; nil for a new one.
        public let original: TableDescription.Trigger?
        /// What `value` was before any edit.
        fileprivate let start: Value?
        public fileprivate(set) var value: Value
        public fileprivate(set) var isDropped = false

        fileprivate var isChanged: Bool { value != start }
        fileprivate var label: String { value.name.isBlank ? "The new trigger" : "The trigger \(value.name)" }
    }

    /// Its name can be changed only while the table is not made.
    public var table: CatalogObject
    /// Nil for a table that is to be made.
    public let original: TableDescription?
    public private(set) var rows: [Row] = []
    /// The rows of the primary key, in its order.
    public private(set) var key: [Row.ID] = []
    private let originalKey: [Row.ID]
    /// The key that went with a dropped column, to bring back if every
    /// column of it is kept after all. Nil once the user makes another.
    private var lostKey: [Row.ID]?
    private var nextID = 0
    public private(set) var foreignKeys: [ForeignKey] = []
    private var nextForeignKeyID = 0
    /// The unique ones the table has, then its checks, then the new ones.
    public private(set) var constraints: [Constraint] = []
    private var nextConstraintID = 0
    public private(set) var indexes: [Index] = []
    private var nextIndexID = 0
    /// In the order the database gave them, then the new ones.
    public private(set) var triggers: [Trigger] = []
    private var nextTriggerID = 0
    /// What is said of the table; blank for nothing.
    public var comment = ""
    /// Those that are set: for a table still to be made, one that is not
    /// here is left to the server.
    public private(set) var options: [TableDescription.Option] = []

    /// A new table.
    public init(creating table: CatalogObject) {
        self.table = table
        original = nil
        originalKey = []
    }

    /// A table that is there, not yet changed.
    public init(editing table: CatalogObject, _ description: TableDescription) {
        self.table = table
        original = description
        rows = description.columns.enumerated().map { Row(id: $0, original: $1, column: $1) }
        nextID = rows.count
        let ids = Dictionary(rows.map { ($0.column.name, $0.id) }, uniquingKeysWith: { first, _ in first })
        originalKey = (description.primaryKey?.columns ?? []).compactMap { ids[$0] }
        key = originalKey
        foreignKeys = description.foreignKeys.enumerated().map { place, key in
            let referenced = key.referencedColumns.compactMap { ids[$0] }
            let isItself = key.points(at: table) && referenced.count == key.referencedColumns.count
            let value = ForeignKey.Value(
                name: key.name, columns: key.columns.compactMap { ids[$0] },
                reference: isItself
                    ? .itself(referenced)
                    : .table(schema: key.referencedSchema, name: key.referencedTable, columns: key.referencedColumns),
                onDelete: key.onDelete, onUpdate: key.onUpdate)
            return ForeignKey(id: place, original: key, start: value, value: value)
        }
        nextForeignKeyID = foreignKeys.count
        let made: [(Constraint.Original, Constraint.Value)] =
            description.uniqueConstraints.map { key in
                (.unique(key), .init(name: key.name, columns: key.columns.compactMap { ids[$0] }))
            }
            + description.checks.map { (.check($0), .init(name: $0.name, kind: .check, expression: $0.expression)) }
        constraints = made.enumerated().map { Constraint(id: $0, original: $1.0, start: $1.1, value: $1.1) }
        nextConstraintID = constraints.count
        let keys = Set((description.uniqueConstraints + [description.primaryKey].compactMap { $0 }).map(\.name))
        indexes = description.indexes.filter { $0.constraint.map(keys.contains) != true }.enumerated().map { place, index in
            let parts = index.parts.compactMap { part -> Index.Part? in
                let term: Index.Part.Term
                switch part.term {
                case .column(let name):
                    guard let id = ids[name] else { return nil }
                    term = .column(id)
                case .expression(let text): term = .expression(text)
                }
                return .init(term, isDescending: part.isDescending, prefixLength: part.prefixLength)
            }
            let value = Index.Value(name: index.name, parts: parts, isUnique: index.isUnique, method: index.method)
            return Index(
                id: place, original: index, start: value, value: value, included: index.includedColumns.compactMap { ids[$0] })
        }
        nextIndexID = indexes.count
        triggers = description.triggers.enumerated().map { place, trigger in
            let value = Trigger.Value(
                name: trigger.name, definition: trigger.definition, function: trigger.functionDefinition ?? "",
                isEnabled: trigger.isEnabled, comment: trigger.comment ?? "")
            return Trigger(id: place, original: trigger, start: value, value: value)
        }
        nextTriggerID = triggers.count
        comment = description.comment ?? ""
        options = description.options
    }

    /// Whether there is anything to lose.
    public var isEdited: Bool {
        guard let original else {
            return !rows.isEmpty || !foreignKeys.isEmpty || !constraints.isEmpty || !indexes.isEmpty || !table.name.isEmpty
                || !triggers.isEmpty || !comment.isEmpty || !options.isEmpty
        }
        return key != originalKey || rows.contains { $0.isDropped || $0.original != $0.column }
            || foreignKeys.contains { $0.isDropped || $0.isChanged }
            || constraints.contains { $0.isDropped || $0.isChanged }
            || indexes.contains { $0.isDropped || $0.isChanged }
            || triggers.contains { $0.isDropped || $0.isChanged }
            || comment != original.comment ?? "" || options != original.options
    }

    // MARK: Editing

    public subscript(id: Row.ID) -> TableDescription.Column? {
        get { rows.first { $0.id == id }?.column }
        set {
            guard let newValue, let place = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[place].column = newValue
        }
    }

    @discardableResult
    public mutating func addColumn(_ column: TableDescription.Column = .init(name: "", type: "")) -> Row.ID {
        defer { nextID += 1 }
        rows.append(Row(id: nextID, original: nil, column: column))
        return nextID
    }

    /// Takes a new column out, and marks one the database has to be dropped.
    /// A primary key it is in goes whole, as what is left of it need not tell
    /// the rows apart. To keep a shorter one, the user says so: takes the
    /// column out of the key first, or picks a key again after.
    public mutating func drop(_ id: Row.ID) {
        guard let place = rows.firstIndex(where: { $0.id == id }) else { return }
        guard let column = rows[place].original else {
            rows.remove(at: place)
            key.removeAll { $0 == id }
            for place in foreignKeys.indices {
                foreignKeys[place].value.columns.removeAll { $0 == id }
                if case .itself(let columns)? = foreignKeys[place].value.reference {
                    foreignKeys[place].value.reference = .itself(columns.filter { $0 != id })
                }
            }
            for place in constraints.indices { constraints[place].value.columns.removeAll { $0 == id } }
            for place in indexes.indices { indexes[place].value.parts.removeAll { $0.term == .column(id) } }
            return
        }
        rows[place].isDropped = true
        // One the key only includes takes it along too, in the database.
        let isIncluded = key == originalKey && keyIndexes(of: original?.primaryKey).contains { $0.uses(column.name) }
        if !key.isEmpty, key.contains(id) || isIncluded {
            lostKey = key
            key = []
        }
    }

    /// Keeps a column that was to be dropped, and the key that went with it
    /// unless there is another by now.
    public mutating func keep(_ id: Row.ID) {
        guard let place = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[place].isDropped = false
        guard let lostKey else { return }
        let dropped = rows.filter(\.isDropped)
        let isWhole = dropped.allSatisfy { row in
            !lostKey.contains(row.id)
                && !(lostKey == originalKey
                    && keyIndexes(of: original?.primaryKey).contains { $0.uses(row.original?.name ?? "") })
        }
        guard isWhole else { return }
        key = lostKey
        self.lostKey = nil
    }

    /// Adds a column at the end of the primary key, or takes it out.
    public mutating func setInKey(_ id: Row.ID, _ isIn: Bool) {
        lostKey = nil
        key.removeAll { $0 == id }
        if isIn, rows.contains(where: { $0.id == id && !$0.isDropped }) { key.append(id) }
    }

    // MARK: Foreign keys

    public subscript(foreignKey id: ForeignKey.ID) -> ForeignKey.Value? {
        get { foreignKeys.first { $0.id == id }?.value }
        set {
            guard let newValue, let place = foreignKeys.firstIndex(where: { $0.id == id }) else { return }
            foreignKeys[place].value = newValue
        }
    }

    @discardableResult
    public mutating func addForeignKey(_ value: ForeignKey.Value = .init()) -> ForeignKey.ID {
        defer { nextForeignKeyID += 1 }
        foreignKeys.append(ForeignKey(id: nextForeignKeyID, original: nil, start: nil, value: value))
        return nextForeignKeyID
    }

    /// Takes a new key out, and marks one the database has to be dropped.
    public mutating func dropForeignKey(_ id: ForeignKey.ID) {
        guard let place = foreignKeys.firstIndex(where: { $0.id == id }) else { return }
        if foreignKeys[place].original == nil {
            foreignKeys.remove(at: place)
        } else {
            foreignKeys[place].isDropped = true
        }
    }

    public mutating func keepForeignKey(_ id: ForeignKey.ID) {
        guard let place = foreignKeys.firstIndex(where: { $0.id == id }) else { return }
        foreignKeys[place].isDropped = false
    }

    /// Whether a key is to go: dropped, or there now and on a column that is
    /// dropped. A new one on such a column is a `problem` instead.
    public func isGone(_ key: ForeignKey) -> Bool {
        key.isDropped || (key.original != nil && droppedColumn(of: key) != nil)
    }

    private func droppedColumn(of key: ForeignKey) -> String? {
        var ids = key.value.columns
        if case .itself(let columns)? = key.value.reference { ids += columns }
        return rows.first { $0.isDropped && ids.contains($0.id) }?.column.name
    }

    private var foreignKeyProblem: String? {
        let kept = foreignKeys.filter { !isGone($0) }
        // Those not touched are the database's own, and right as they are.
        for key in kept where key.isChanged {
            if key.original != nil, key.value.name.isBlank { return "A foreign key has no name." }
            if let column = droppedColumn(of: key) { return "\(key.label) uses the column \(column), which is dropped." }
            if key.value.columns.isEmpty { return "\(key.label) needs a column." }
            let referenced: Int
            switch key.value.reference {
            case nil: return "\(key.label) needs a table to point at."
            case .itself(let columns)?: referenced = columns.count
            case .table(_, _, let columns)?: referenced = columns.count
            }
            if referenced == 0 { return "\(key.label) needs a column to point at." }
            let count = key.value.columns.count
            if referenced != count {
                return "\(key.label) has \(count) column\(count == 1 ? "" : "s") but points at \(referenced)."
            }
        }
        var names: Set<String> = []
        if let twice = kept.map(\.value.name).first(where: { !$0.isBlank && !names.insert($0).inserted }) {
            return "Two foreign keys are called \(twice)."
        }
        return nil
    }

    /// The key by the names its columns have now.
    private func description(of key: ForeignKey) -> TableDescription.ForeignKey {
        let value = key.value
        var made = key.original ?? .init(name: "", columns: [], referencedTable: "", referencedColumns: [])
        made.name = value.name.isBlank ? "" : value.name
        made.columns = value.columns.compactMap { self[$0]?.name }
        made.onDelete = value.onDelete
        made.onUpdate = value.onUpdate
        switch value.reference {
        case .itself(let columns)?:
            if case .itself? = key.start?.reference {} else { made.referencedSchema = table.schema }
            made.referencedTable = table.name
            made.referencedColumns = columns.compactMap { self[$0]?.name }
        case .table(let schema, let name, let columns)?:
            made.referencedSchema = schema
            made.referencedTable = name
            made.referencedColumns = columns
        case nil: break
        }
        return made
    }

    // MARK: Unique and check constraints

    public subscript(constraint id: Constraint.ID) -> Constraint.Value? {
        get { constraints.first { $0.id == id }?.value }
        set {
            guard var newValue, let place = constraints.firstIndex(where: { $0.id == id }) else { return }
            if let start = constraints[place].start { newValue.kind = start.kind }
            constraints[place].value = newValue
        }
    }

    @discardableResult
    public mutating func addConstraint(_ value: Constraint.Value = .init()) -> Constraint.ID {
        defer { nextConstraintID += 1 }
        constraints.append(Constraint(id: nextConstraintID, original: nil, start: nil, value: value))
        return nextConstraintID
    }

    /// Takes a new one out, and marks one the database has to be dropped.
    public mutating func dropConstraint(_ id: Constraint.ID) {
        guard let place = constraints.firstIndex(where: { $0.id == id }) else { return }
        if constraints[place].isNew {
            constraints.remove(at: place)
        } else {
            constraints[place].isDropped = true
        }
    }

    public mutating func keepConstraint(_ id: Constraint.ID) {
        guard let place = constraints.firstIndex(where: { $0.id == id }) else { return }
        constraints[place].isDropped = false
    }

    /// As for a foreign key. A check goes only when the user drops it: what
    /// it uses is the database's to read.
    public func isGone(_ constraint: Constraint) -> Bool {
        if constraint.isDropped { return true }
        guard case .unique(let key)? = constraint.original else { return false }
        // What it only includes cannot be changed here.
        let dropped = droppedColumns
        return droppedColumn(of: constraint) != nil
            || keyIndexes(of: key).contains { $0.includedColumns.contains(where: dropped.contains) }
    }

    private func droppedColumn(of constraint: Constraint) -> String? {
        guard constraint.value.kind == .unique else { return nil }
        return rows.first { $0.isDropped && constraint.value.columns.contains($0.id) }?.column.name
    }

    private var constraintProblem: String? {
        let kept = constraints.filter { !isGone($0) }
        for constraint in kept where constraint.isChanged {
            if !constraint.isNew, constraint.value.name.isBlank { return "A constraint has no name." }
            switch constraint.value.kind {
            case .unique:
                if let column = droppedColumn(of: constraint) {
                    return "\(constraint.label) uses the column \(column), which is dropped."
                }
                if key(of: constraint).columns.isEmpty { return "\(constraint.label) needs a column." }
            case .check:
                if constraint.value.expression.isBlank { return "\(constraint.label) needs an expression." }
            }
            // One database lets a check have a unique constraint's name, another does not.
            let value = constraint.value
            if !value.name.isBlank,
                kept.contains(where: { $0.id != constraint.id && $0.value.kind == value.kind && $0.value.name == value.name })
            {
                return "Two \(value.kind == .unique ? "unique constraints" : "checks") are called \(value.name)."
            }
        }
        return nil
    }

    /// The constraint by the names its columns have now.
    private func key(of constraint: Constraint) -> TableDescription.Key {
        var key = TableDescription.Key(name: "", columns: [])
        if case .unique(let original)? = constraint.original { key = original }
        key.name = constraint.value.name.isBlank ? "" : constraint.value.name
        key.columns = names(of: constraint.value.columns, since: constraint.start?.columns, of: key.columns)
        return key
    }

    /// What a key's columns are called now, with those that only the server knows: a graph table's own have no row here.
    private func names(of columns: [Row.ID], since start: [Row.ID]?, of before: [String]) -> [String] {
        let rows = Dictionary(self.rows.compactMap { row in row.original.map { ($0.name, row.column.name) } }, uniquingKeysWith: { first, _ in first })
        if columns == start { return before.map { rows[$0] ?? $0 } }
        return before.filter { rows[$0] == nil } + columns.compactMap { self[$0]?.name }
    }

    private func check(of constraint: Constraint) -> TableDescription.Check {
        var check = TableDescription.Check(name: "", expression: "")
        if case .check(let original)? = constraint.original { check = original }
        check.name = constraint.value.name.isBlank ? "" : constraint.value.name
        check.expression = constraint.value.expression
        return check
    }

    // MARK: Indexes

    public subscript(index id: Index.ID) -> Index.Value? {
        get { indexes.first { $0.id == id }?.value }
        set {
            guard let newValue, let place = indexes.firstIndex(where: { $0.id == id }), !indexes[place].isForConstraint
            else { return }
            indexes[place].value = newValue
        }
    }

    @discardableResult
    public mutating func addIndex(_ value: Index.Value = .init()) -> Index.ID {
        defer { nextIndexID += 1 }
        indexes.append(Index(id: nextIndexID, original: nil, start: nil, value: value, included: []))
        return nextIndexID
    }

    /// Takes a new one out, and marks one the database has to be dropped.
    public mutating func dropIndex(_ id: Index.ID) {
        guard let place = indexes.firstIndex(where: { $0.id == id }) else { return }
        if indexes[place].original == nil {
            indexes.remove(at: place)
        } else {
            indexes[place].isDropped = true
        }
    }

    public mutating func keepIndex(_ id: Index.ID) {
        guard let place = indexes.firstIndex(where: { $0.id == id }) else { return }
        indexes[place].isDropped = false
    }

    /// As for a foreign key. What an expression in it uses is the database's to read.
    public func isGone(_ index: Index) -> Bool {
        index.isDropped || (index.original != nil && droppedColumn(of: index) != nil)
    }

    private func droppedColumn(of index: Index) -> String? {
        rows.first { row in
            row.isDropped && (index.included.contains(row.id) || index.value.parts.contains { $0.term == .column(row.id) })
        }?.column.name
    }

    private var indexProblem: String? {
        let kept = indexes.filter { !isGone($0) }
        for index in kept where index.isChanged {
            if index.original != nil, index.value.name.isBlank { return "An index has no name." }
            if let column = droppedColumn(of: index) { return "\(index.label) uses the column \(column), which is dropped." }
            // One of the whole table has none to begin with.
            if index.value.parts.isEmpty, index.original?.parts.isEmpty != true || index.original?.method != index.value.method { return "\(index.label) needs a column." }
            let name = index.value.name
            guard !name.isBlank else { continue }
            if kept.contains(where: { $0.id != index.id && $0.value.name == name }) { return "Two indexes are called \(name)." }
            // A unique constraint is an index of its name too.
            if constraints.contains(where: { $0.value.kind == .unique && $0.value.name == name && !isGone($0) }) {
                return "An index and a unique constraint are both called \(name)."
            }
        }
        return nil
    }

    /// The index by the names its columns have now.
    private func description(of index: Index) -> TableDescription.Index {
        let value = index.value
        var made = index.original ?? .init(name: "", parts: [], method: "")
        made.name = value.name.isBlank ? "" : value.name
        made.parts = value.parts.compactMap { part in
            let term: TableDescription.Index.Part.Term
            switch part.term {
            case .column(let id):
                guard let name = self[id]?.name else { return nil }
                term = .column(name)
            case .expression(let text): term = .expression(text)
            }
            return .init(term, isDescending: part.isDescending, prefixLength: part.prefixLength)
        }
        let known = Set(original?.columns.map(\.name) ?? [])
        made.includedColumns = index.included.compactMap { self[$0]?.name } + made.includedColumns.filter { !known.contains($0) }
        made.isUnique = value.isUnique
        made.method = value.method
        return made
    }

    // MARK: Triggers

    public subscript(trigger id: Trigger.ID) -> Trigger.Value? {
        get { triggers.first { $0.id == id }?.value }
        set {
            guard let newValue, let place = triggers.firstIndex(where: { $0.id == id }) else { return }
            triggers[place].value = newValue
        }
    }

    @discardableResult
    public mutating func addTrigger(_ value: Trigger.Value = .init()) -> Trigger.ID {
        defer { nextTriggerID += 1 }
        triggers.append(Trigger(id: nextTriggerID, original: nil, start: nil, value: value))
        return nextTriggerID
    }

    /// Takes a new one out, and marks one the database has to be dropped.
    public mutating func dropTrigger(_ id: Trigger.ID) {
        guard let place = triggers.firstIndex(where: { $0.id == id }) else { return }
        if triggers[place].original == nil {
            triggers.remove(at: place)
        } else {
            triggers[place].isDropped = true
        }
    }

    public mutating func keepTrigger(_ id: Trigger.ID) {
        guard let place = triggers.firstIndex(where: { $0.id == id }) else { return }
        triggers[place].isDropped = false
    }

    private var triggerProblem: String? {
        let kept = triggers.filter { !$0.isDropped }
        for trigger in kept where trigger.isChanged {
            if trigger.value.name.isBlank {
                return trigger.value.definition.isBlank ? "A trigger has no name." : "A trigger's statement does not say its name."
            }
            // The server does not give that of an encrypted one, which can be switched off all the same.
            if trigger.value.definition.isBlank, trigger.original?.definition.isBlank != true { return "\(trigger.label) needs its CREATE TRIGGER statement." }
        }
        var names: Set<String> = []
        if let twice = kept.map(\.value.name).first(where: { !$0.isBlank && !names.insert($0).inserted }) {
            return "Two triggers are called \(twice)."
        }
        return nil
    }

    private func description(of trigger: Trigger) -> TableDescription.Trigger {
        let value = trigger.value
        var made = trigger.original ?? .init(name: "", definition: "")
        made.name = value.name
        made.definition = value.definition
        made.functionDefinition = value.function.isBlank ? nil : value.function
        made.isEnabled = value.isEnabled
        made.comment = value.comment.isBlank ? nil : value.comment
        return made
    }

    // MARK: Options

    /// Sets an option. A blank value is none: the option goes back to what
    /// the table has, or is left to the server for a table that has none.
    public mutating func setOption(_ option: TableDescription.Option) {
        var option = option
        if option.value.isBlank {
            guard let had = original?.options.first(where: { $0.id == option.id }) else {
                options.removeAll { $0.id == option.id }
                return
            }
            option = had
        }
        if let place = options.firstIndex(where: { $0.id == option.id }) {
            options[place] = option
        } else {
            options.append(option)
        }
    }

    // MARK: What it comes to

    /// What is still missing, in the user's words; nil when it can be written.
    public var problem: String? {
        if table.name.isBlank { return "The table needs a name." }
        let kept = rows.filter { !$0.isDropped }.map(\.column)
        if kept.isEmpty { return original == nil ? "Add a column first." : "A table needs at least one column." }
        if kept.contains(where: \.name.isBlank) { return "A column has no name." }
        if let column = kept.first(where: \.type.isBlank) { return "The column \(column.name) needs a type." }
        for column in kept {
            if case .expression(let expression, _)? = column.generation, expression.isBlank {
                return "The computed column \(column.name) needs an expression."
            }
        }
        var names: Set<String> = []
        if let twice = kept.first(where: { !names.insert($0.name).inserted }) {
            return "Two columns are called \(twice.name)."
        }
        return constraintProblem ?? foreignKeyProblem ?? indexProblem ?? triggerProblem
    }

    /// The draft of it. What uses a dropped column is dropped as well.
    public func draft() throws -> TableDraft {
        if let problem { throw DatabaseError(kind: .query, message: problem) }
        guard let original else {
            var draft = TableDraft(creating: table)
            draft.columns = rows.map { .init($0.column) }
            if !key.isEmpty { draft.primaryKey = .init(.init(name: "", columns: keyColumns)) }
            draft.foreignKeys = foreignKeys.map { .init(description(of: $0)) }
            draft.uniqueConstraints = constraints.filter { $0.value.kind == .unique }.map { .init(key(of: $0)) }
            draft.checks = constraints.filter { $0.value.kind == .check }.map { .init(check(of: $0)) }
            draft.indexes = indexes.map { .init(description(of: $0)) }
            draft.triggers = triggers.map { .init(description(of: $0)) }
            draft.comment = comment.isBlank ? nil : comment
            draft.options = options
            return draft
        }

        var draft = TableDraft(editing: table, original)
        let dropped = droppedColumns
        draft.columns.removeAll { dropped.contains($0.value.name) }
        for constraint in constraints where isGone(constraint) {
            switch constraint.original {
            case .unique(let key)?: draft.uniqueConstraints.removeAll { $0.original?.name == key.name }
            case .check(let check)?: draft.checks.removeAll { $0.original?.name == check.name }
            case nil: break
            }
        }
        let goneForeignKeys = Set(foreignKeys.filter(isGone).compactMap { $0.original?.name })
        draft.foreignKeys.removeAll { goneForeignKeys.contains($0.value.name) }
        let goneIndexes = Set(indexes.filter(isGone).compactMap { $0.original?.name })
        draft.indexes.removeAll { goneIndexes.contains($0.value.name) }

        let old = rows.filter { !$0.isDropped }.compactMap { row in row.original.map { ($0, row.column) } }
        let renamed = old.filter { $0.0.name != $0.1.name }.map { (old: $0.0.name, new: $0.1.name) }
        for step in TableChanges.renames(renamed) {
            guard let place = draft.columns.firstIndex(where: { $0.value.name == step.old }) else { continue }
            draft.renameColumn(at: place, to: step.new)
        }
        for (_, column) in old {
            guard let place = draft.columns.firstIndex(where: { $0.value.name == column.name }) else { continue }
            draft.columns[place].value = column
        }
        draft.columns += rows.filter { $0.original == nil }.map { .init($0.column) }

        // One not touched has its columns' new names by now.
        for key in foreignKeys where key.isChanged && !isGone(key) {
            if let old = key.original {
                guard let place = draft.foreignKeys.firstIndex(where: { $0.original?.name == old.name }) else { continue }
                draft.foreignKeys[place].value = description(of: key)
            } else {
                draft.foreignKeys.append(.init(description(of: key)))
            }
        }

        for constraint in constraints where constraint.isChanged && !isGone(constraint) {
            switch constraint.original {
            case .unique(let old)?:
                guard let place = draft.uniqueConstraints.firstIndex(where: { $0.original?.name == old.name }) else { continue }
                draft.uniqueConstraints[place].value = key(of: constraint)
            case .check(let old)?:
                guard let place = draft.checks.firstIndex(where: { $0.original?.name == old.name }) else { continue }
                draft.checks[place].value = check(of: constraint)
            case nil:
                switch constraint.value.kind {
                case .unique: draft.uniqueConstraints.append(.init(key(of: constraint)))
                case .check: draft.checks.append(.init(check(of: constraint)))
                }
            }
        }

        for index in indexes where index.isChanged && !isGone(index) {
            if let old = index.original {
                guard let place = draft.indexes.firstIndex(where: { $0.original?.name == old.name }) else { continue }
                draft.indexes[place].value = description(of: index)
            } else {
                draft.indexes.append(.init(description(of: index)))
            }
        }

        // One of only a graph table's own columns has no row to be in `key`, and is not dropped for that.
        let isHidden = originalKey.isEmpty && original.primaryKey != nil
        if key.isEmpty, !isHidden {
            draft.primaryKey = nil
        } else if let old = original.primaryKey, keyIndexes(of: old).contains(where: { index in
            index.includedColumns.contains(where: dropped.contains)
        }) {
            // Made anew, not changed: the old one's definition includes a column that is gone.
            draft.primaryKey = .init(.init(name: old.name, columns: keyColumns, comment: old.comment))
        } else if draft.primaryKey != nil {
            draft.primaryKey?.value.columns = names(of: key, since: originalKey, of: original.primaryKey?.columns ?? [])
        } else {
            draft.primaryKey = .init(.init(name: "", columns: keyColumns))
        }

        let goneTriggers = Set(triggers.filter(\.isDropped).compactMap { $0.original?.name })
        draft.triggers.removeAll { goneTriggers.contains($0.value.name) }
        for trigger in triggers where trigger.isChanged && !trigger.isDropped {
            if let old = trigger.original {
                guard let place = draft.triggers.firstIndex(where: { $0.original?.name == old.name }) else { continue }
                draft.triggers[place].value = description(of: trigger)
            } else {
                draft.triggers.append(.init(description(of: trigger)))
            }
        }
        draft.comment = comment.isBlank ? nil : comment
        draft.options = options
        return draft
    }

    /// What goes along with the dropped columns, and what might: a sentence
    /// for each, to read before the statements are run.
    public var warnings: [String] {
        guard original != nil else { return [] }
        var warnings = sharedFunctionWarnings
        guard !droppedColumns.isEmpty else { return warnings }
        if key.isEmpty, !originalKey.isEmpty { warnings.append("The primary key is dropped, and the table is left without one.") }
        warnings += droppedUniqueConstraints.map { "The unique constraint \($0.name) is dropped with its column." }
        warnings += droppedForeignKeys.map { "The foreign key \($0.name) is dropped with its column." }
        warnings += droppedIndexes.map { "The index \($0.name) is dropped with its column." }
        // Expressions are the database's to read: this only finds the name in them.
        for column in droppedColumns.sorted() {
            // One with a new expression is made after the column is gone, and stays or is refused.
            for check in constraints
            where !check.isNew && !check.isDropped && check.value.kind == .check
                && check.value.expression == check.start?.expression && check.value.expression.mentions(column) {
                warnings.append("The check \(check.value.name) mentions \(column): the database may drop it too.")
            }
            for index in indexes
            where index.original != nil && !isGone(index) && index.expressions.contains(where: { $0.mentions(column) }) {
                warnings.append("The index \(index.value.name) mentions \(column): the database may drop it too.")
            }
        }
        return warnings
    }

    /// A trigger's function is not the table's own: one that is edited here
    /// is edited for every trigger that runs it, which the user cannot see
    /// from this table.
    private var sharedFunctionWarnings: [String] {
        var said: Set<String> = []
        return triggers.compactMap { trigger in
            guard !trigger.isDropped, let original = trigger.original, !original.functionUsers.isEmpty,
                !trigger.value.function.isBlank, trigger.value.function != trigger.start?.function
            else { return nil }
            let function = original.function.map { ($0.schema.map { $0 + "." } ?? "") + $0.name + "()" } ?? "of \(trigger.value.name)"
            guard said.insert(function).inserted else { return nil }
            let users = original.functionUsers
            let more = users.count - 3
            let names = users.prefix(3).joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
            return "The function \(function) also runs \(users.count == 1 ? "another trigger" : "\(users.count) other triggers"), "
                + "which \(users.count == 1 ? "changes" : "change") with it: \(names)."
        }
    }

    private var keyColumns: [String] { key.compactMap { self[$0]?.name } }
    private var droppedColumns: Set<String> { Set(rows.filter(\.isDropped).compactMap { $0.original?.name }) }

    private func keyIndexes(of key: TableDescription.Key?) -> [TableDescription.Index] {
        guard let key else { return [] }
        return original?.indexes.filter { $0.constraint == key.name } ?? []
    }

    /// Those that go with a column, not those the user dropped.
    private var droppedUniqueConstraints: [TableDescription.Key] {
        constraints.filter { !$0.isDropped && isGone($0) }.compactMap {
            if case .unique(let key)? = $0.original { key } else { nil }
        }
    }

    private var droppedForeignKeys: [TableDescription.ForeignKey] {
        foreignKeys.filter { !$0.isDropped && isGone($0) }.compactMap(\.original)
    }

    private var droppedIndexes: [TableDescription.Index] {
        indexes.filter { !$0.isDropped && isGone($0) }.compactMap(\.original)
    }
}

extension TableDescription.Index {
    fileprivate func uses(_ column: String) -> Bool {
        includedColumns.contains(column) || parts.contains { $0.term == .column(column) }
    }
}

extension String {
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }

    /// Whether a name stands in it as a word of its own.
    fileprivate func mentions(_ name: String) -> Bool {
        let (text, name) = (Array(lowercased()), Array(name.lowercased()))
        guard !name.isEmpty, text.count >= name.count else { return false }
        func isWord(_ place: Int) -> Bool {
            text.indices.contains(place) && (text[place].isLetter || text[place].isNumber || text[place] == "_")
        }
        return (0...(text.count - name.count)).contains { start in
            text[start..<(start + name.count)].elementsEqual(name) && !isWord(start - 1) && !isWord(start + name.count)
        }
    }
}
