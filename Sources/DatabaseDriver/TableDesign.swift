/// A table's columns and primary key as they are being edited, one row for
/// each column. `draft()` says what they come to. Unlike `TableDraft` it can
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
    }

    /// Whether there is anything to lose.
    public var isEdited: Bool {
        guard original != nil else { return !rows.isEmpty || !table.name.isEmpty }
        return key != originalKey || rows.contains { $0.isDropped || $0.original != $0.column }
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
        return nil
    }

    /// The draft of it. What uses a dropped column is dropped as well.
    public func draft() throws -> TableDraft {
        if let problem { throw DatabaseError(kind: .query, message: problem) }
        guard let original else {
            var draft = TableDraft(creating: table)
            draft.columns = rows.map { .init($0.column) }
            if !key.isEmpty { draft.primaryKey = .init(.init(name: "", columns: keyColumns)) }
            return draft
        }

        var draft = TableDraft(editing: table, original)
        let dropped = droppedColumns
        draft.columns.removeAll { dropped.contains($0.value.name) }
        let keys = Set(droppedUniqueConstraints.map(\.name))
        draft.uniqueConstraints.removeAll { keys.contains($0.value.name) }
        let foreignKeys = Set(droppedForeignKeys.map(\.name))
        draft.foreignKeys.removeAll { foreignKeys.contains($0.value.name) }
        let indexes = Set(droppedIndexes.map(\.name))
        draft.indexes.removeAll { indexes.contains($0.value.name) }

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

        if key.isEmpty {
            draft.primaryKey = nil
        } else if let old = original.primaryKey, keyIndexes(of: old).contains(where: { index in
            index.includedColumns.contains(where: dropped.contains)
        }) {
            // Made anew, not changed: the old one's definition includes a column that is gone.
            draft.primaryKey = .init(.init(name: old.name, columns: keyColumns, comment: old.comment))
        } else if draft.primaryKey != nil {
            draft.primaryKey?.value.columns = keyColumns
        } else {
            draft.primaryKey = .init(.init(name: "", columns: keyColumns))
        }
        return draft
    }

    /// What goes along with the dropped columns, and what might: a sentence
    /// for each, to read before the statements are run.
    public var warnings: [String] {
        guard let original, !droppedColumns.isEmpty else { return [] }
        var warnings: [String] = []
        if key.isEmpty, !originalKey.isEmpty { warnings.append("The primary key is dropped, and the table is left without one.") }
        warnings += droppedUniqueConstraints.map { "The unique constraint \($0.name) is dropped with its column." }
        warnings += droppedForeignKeys.map { "The foreign key \($0.name) is dropped with its column." }
        warnings += droppedIndexes.map { "The index \($0.name) is dropped with its column." }
        // Expressions are the database's to read: this only finds the name in them.
        let gone = Set(droppedIndexes.map(\.name))
        for column in droppedColumns.sorted() {
            for check in original.checks where check.expression.mentions(column) {
                warnings.append("The check \(check.name) mentions \(column): the database may drop it too.")
            }
            for index in original.indexes where !gone.contains(index.name) && index.expressions.contains(where: { $0.mentions(column) }) {
                warnings.append("The index \(index.name) mentions \(column): the database may drop it too.")
            }
        }
        return warnings
    }

    private var keyColumns: [String] { key.compactMap { self[$0]?.name } }
    private var droppedColumns: Set<String> { Set(rows.filter(\.isDropped).compactMap { $0.original?.name }) }

    private func keyIndexes(of key: TableDescription.Key?) -> [TableDescription.Index] {
        guard let key else { return [] }
        return original?.indexes.filter { $0.constraint == key.name } ?? []
    }

    private var droppedUniqueConstraints: [TableDescription.Key] {
        let dropped = droppedColumns
        return (original?.uniqueConstraints ?? []).filter { key in
            !dropped.isDisjoint(with: key.columns)
                || keyIndexes(of: key).contains { index in dropped.contains(where: index.uses) }
        }
    }

    private var droppedForeignKeys: [TableDescription.ForeignKey] {
        let dropped = droppedColumns
        return (original?.foreignKeys ?? []).filter {
            !dropped.isDisjoint(with: $0.columns) || ($0.points(at: table) && !dropped.isDisjoint(with: $0.referencedColumns))
        }
    }

    /// Not those of keys, which follow them.
    private var droppedIndexes: [TableDescription.Index] {
        let dropped = droppedColumns
        let keys = Set(((original?.uniqueConstraints ?? []) + [original?.primaryKey].compactMap { $0 }).map(\.name))
        return (original?.indexes ?? []).filter { index in
            index.constraint.map(keys.contains) != true && dropped.contains(where: index.uses)
        }
    }
}

extension TableDescription.Index {
    fileprivate func uses(_ column: String) -> Bool {
        includedColumns.contains(column) || parts.contains { $0.term == .column(column) }
    }
    fileprivate var expressions: [String] {
        parts.compactMap { if case .expression(let text) = $0.term { text } else { nil } } + [predicate].compactMap { $0 }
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
