import DatabaseDriver
import Foundation

extension MySQLDriver {
    public func script(for draft: TableDraft) throws -> TableScript {
        TableScript(statements: try MySQLTableWriter(draft).statements(), isAtomic: false)
    }
}

/// Writes what a draft changes as MySQL's statements, as few as will do:
/// each is done for good before the next one starts. MySQL has a column
/// stated whole to change any of it, and an index made anew.
private struct MySQLTableWriter {
    private let draft: TableDraft
    private let changes: TableChanges
    private let table: String

    init(_ draft: TableDraft) throws {
        guard draft.table.kind == .table else {
            throw DatabaseError(kind: .query, message: "A \(draft.table.kind.rawValue) cannot be designed as a table.")
        }
        self.draft = draft
        changes = try TableChanges(draft)
        table = MySQLConnection.qualified(draft.table.schema, draft.table.name)
    }

    private static func quoted(_ name: String) -> String { MySQLConnection.quoted(name) }
    private static func list(_ names: [String]) -> String { "(" + names.map(quoted).joined(separator: ", ") + ")" }
    private static func refusal(_ message: String) -> DatabaseError { DatabaseError(kind: .query, message: message) }

    func statements() throws -> [String] {
        let (oldTriggers, newTriggers) = triggers()
        var statements = oldTriggers.map {
            "DROP TRIGGER \(MySQLConnection.qualified(draft.table.schema, $0.name))"
        }
        if draft.original == nil {
            let lines = try changes.columns.added.map(column) + keysToAdd() + constraintsToAdd()
            let options = try self.options()
            statements.append(
                "CREATE TABLE \(table) (\n    " + lines.joined(separator: ",\n    ") + "\n)"
                    + (options.isEmpty ? "" : " " + options.joined(separator: " ")))
        } else {
            // On their own: a key dropped and added in one statement is refused for its name.
            let foreignKeys = changes.foreignKeys.dropped + changes.foreignKeys.changed.map(\.old)
            statements += alter(foreignKeys.map { "DROP FOREIGN KEY \(Self.quoted($0.name))" })
            statements += alter(renames())
            var actions = drops()
            actions += try columnChanges()
            actions += renamedIndexes().map { "RENAME INDEX \(Self.quoted($0.old)) TO \(Self.quoted($0.new))" }
            actions += try changes.columns.added.map { "ADD COLUMN " + (try column($0)) }
            actions += (try keysToAdd() + constraintsToAdd()).map { "ADD " + $0 }
            actions += try options()
            statements += alter(actions)
        }
        return statements + newTriggers.map(\.definition)
    }

    private func alter(_ actions: [String]) -> [String] {
        guard !actions.isEmpty else { return [] }
        return ["ALTER TABLE \(table)" + (actions.count == 1 ? " " : "\n    ") + actions.joined(separator: ",\n    ")]
    }

    private func drops() -> [String] {
        let isKeyRemade = !changes.primaryKey.dropped.isEmpty || changes.primaryKey.changed.contains(where: isRemade)
        let indexes =
            changes.uniqueConstraints.dropped.map(\.name) + changes.uniqueConstraints.changed.filter(isRemade).map(\.old.name)
            + droppedIndexes().filter { renamedColumns.isEmpty || !hasExpression($0) }.map(\.name)
        return (isKeyRemade ? ["DROP PRIMARY KEY"] : [])
            + indexes.map { "DROP INDEX \(Self.quoted($0))" }
            + (renamedColumns.isEmpty ? droppedChecks() : [])
            + changes.columns.dropped.map { "DROP COLUMN \(Self.quoted(displaced[$0.name] ?? $0.name))" }
    }

    private func droppedChecks() -> [String] {
        (changes.checks.dropped + changes.checks.changed.map(\.old)).map { "DROP CONSTRAINT \(Self.quoted($0.name))" }
    }

    private func droppedIndexes() -> [TableDescription.Index] {
        changes.indexes.dropped + changes.indexes.changed.filter(isRemade).map(\.old)
    }

    private func hasExpression(_ index: TableDescription.Index) -> Bool {
        index.parts.contains { if case .expression = $0.term { true } else { false } }
    }

    private var renamedColumns: [(old: String, new: String)] {
        changes.columns.changed.filter(\.isRenamed).map { ($0.old.name, $0.new.name) }
    }

    /// Dropped columns whose name another takes, and the one they wait under.
    private var displaced: [String: String] {
        let taken = Set(renamedColumns.map { $0.new.lowercased() })
        let names = changes.columns.dropped.map(\.name).filter { taken.contains($0.lowercased()) }
        return Dictionary(names.enumerated().map { ($1, "ttyrant_dropped_\($0)") }, uniquingKeysWith: { $1 })
    }

    /// In a statement of their own: a column of a foreign key, of this table
    /// or another's, cannot be renamed in one that copies the table. A check
    /// or an index on an expression stands in the way of a rename, so those
    /// that go do so here.
    private func renames() -> [String] {
        let columns = displaced.sorted { $0.key < $1.key }.map { (old: $0.key, new: $0.value) } + renamedColumns
        guard !columns.isEmpty else { return [] }
        return droppedChecks() + droppedIndexes().filter(hasExpression).map { "DROP INDEX \(Self.quoted($0.name))" }
            + columns.map { "RENAME COLUMN \(Self.quoted($0.old)) TO \(Self.quoted($0.new))" }
    }

    // MARK: Columns

    private func column(_ column: TableDescription.Column) throws -> String { try self.column(column, defaultCollation: nil) }

    /// `defaultCollation` is written for a column that has none of its own.
    private func column(_ column: TableDescription.Column, defaultCollation: String?) throws -> String {
        var line = "\(Self.quoted(column.name)) \(column.type)"
        if let collation = column.collation {
            line += " COLLATE \(collation)"
        } else if let defaultCollation {
            line += " " + defaultCollation
        }
        if case .expression(let expression, let isStored)? = column.generation {
            line += " GENERATED ALWAYS AS (\(expression)) \(isStored ? "STORED" : "VIRTUAL")"
        }
        if !column.isNullable {
            line += " NOT NULL"
        } else if column.generation == nil, column.type.lowercased().hasPrefix("timestamp") {
            // Which on some servers is otherwise not nullable.
            line += " NULL"
        }
        switch column.generation {
        case .identity?: throw Self.refusal("MySQL has no identity columns: make \(column.name) AUTO_INCREMENT.")
        case .autoIncrement?: line += " AUTO_INCREMENT"
        case .expression?: break
        case nil:
            if let value = column.defaultValue { line += " DEFAULT \(value)" }
            if let value = column.onUpdate { line += " ON UPDATE \(value)" }
        }
        if let comment = column.comment { line += " COMMENT \(MySQLConnection.string(comment))" }
        if let attributes = column.attributes { line += " \(attributes)" }
        return line
    }

    /// The table's collation is only what new columns get. One that is said
    /// to have the table's must be told when that changes.
    private func columnChanges() throws -> [String] {
        let collation = changes.options.first { $0.id == "collation" }.map { "COLLATE \($0.value)" }
            ?? changes.options.first { $0.id == "charset" }.map { "CHARACTER SET \($0.value)" }
        let changed = Dictionary(changes.columns.changed.map { ($0.old.name, $0) }, uniquingKeysWith: { $1 })
        return try draft.columns.compactMap { item in
            guard let original = item.original else { return nil }
            let change = changed[original.name]
            let new = change?.new ?? item.value
            let follows = collation != nil && new.collation == nil && Self.holdsText(new.type)
            // A new name was given before.
            guard change?.differs(ignoring: { _ in }) == true || follows else { return nil }
            return "MODIFY COLUMN " + (try column(new, defaultCollation: follows ? collation : nil))
        }
    }

    private static func holdsText(_ type: String) -> Bool {
        let word = String(type.lowercased().prefix { $0.isLetter })
        return ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set"].contains(word)
    }

    // MARK: Keys and indexes

    /// A primary key is always named PRIMARY.
    private func isRemade(_ change: TableChanges.Change<TableDescription.Key>) -> Bool { change.differs { _ in } }
    private func isRemade(_ change: TableChanges.Change<TableDescription.Index>) -> Bool { change.differs { _ in } }

    private func renamedIndexes() -> [(old: String, new: String)] {
        changes.uniqueConstraints.changed.filter { !isRemade($0) }.map { ($0.old.name, $0.new.name) }
            + changes.indexes.changed.filter { !isRemade($0) }.map { ($0.old.name, $0.new.name) }
    }

    private func keysToAdd() throws -> [String] {
        let primary = changes.primaryKey.changed.filter(isRemade).map { ($0.new, Optional($0.old)) }
            + changes.primaryKey.added.map { ($0, nil) }
        let unique = changes.uniqueConstraints.changed.filter(isRemade).map { ($0.new, Optional($0.old)) }
            + changes.uniqueConstraints.added.map { ($0, nil) }
        return try primary.map { "PRIMARY KEY " + (try index(for: $0.0, $0.1)) }
            + unique.map { "UNIQUE KEY " + (try index(for: $0.0, $0.1)) }
            + (changes.indexes.changed.filter(isRemade).map(\.new) + changes.indexes.added).map { index in
                let kind = ["fulltext": "FULLTEXT ", "spatial": "SPATIAL "][index.method] ?? (index.isUnique ? "UNIQUE " : "")
                return kind + "KEY " + (try self.index(index))
            }
    }

    /// A key is its index, which may say more than the key does.
    private func index(for key: TableDescription.Key, _ old: TableDescription.Key?) throws -> String {
        var index = old.flatMap(changes.index(enforcing:)) ?? .init(name: key.name, parts: [], method: "btree")
        // PRIMARY needs no saying.
        index.name = changes.primaryKey.added.contains(key) || old?.name == "PRIMARY" ? "" : key.name
        index.parts = key.columns.map { column in index.parts.first { $0.term == .column(column) } ?? .init(.column(column)) }
        return try self.index(index)
    }

    /// From its name on.
    private func index(_ index: TableDescription.Index) throws -> String {
        guard index.includedColumns.isEmpty, index.predicate == nil else {
            throw Self.refusal("MySQL has no index with included columns or a condition: \(index.name) cannot be made.")
        }
        let parts = index.parts.map { part in
            let term =
                switch part.term {
                case .column(let column): Self.quoted(column) + (part.prefixLength.map { "(\($0))" } ?? "")
                case .expression(let expression): "(\(expression))"
                }
            return term + (part.isDescending ? " DESC" : "")
        }
        var line = index.name.isEmpty ? "" : Self.quoted(index.name) + " "
        if index.method == "hash" { line += "USING HASH " }
        line += "(\(parts.joined(separator: ", ")))"
        if let comment = index.comment { line += " COMMENT \(MySQLConnection.string(comment))" }
        if var attributes = index.attributes {
            // Only a full-text index has a parser, and one may have been that before.
            if index.method != "fulltext" {
                attributes = attributes.replacingOccurrences(of: " ?WITH PARSER `[^`]+`", with: "", options: .regularExpression)
            }
            if !attributes.isEmpty { line += " \(attributes)" }
        }
        return line
    }

    // MARK: Constraints, options and triggers

    private func constraintsToAdd() -> [String] {
        func named(_ name: String) -> String { name.isEmpty ? "" : "CONSTRAINT \(Self.quoted(name)) " }
        let checks = (changes.checks.changed.map(\.new) + changes.checks.added).map { check in
            named(check.name) + "CHECK (\(check.expression))" + (check.isEnforced ? "" : " NOT ENFORCED")
        }
        let foreignKeys = (changes.foreignKeys.changed.map(\.new) + changes.foreignKeys.added).map { key in
            named(key.name) + "FOREIGN KEY \(Self.list(key.columns)) REFERENCES "
                + "\(MySQLConnection.qualified(key.referencedSchema, key.referencedTable)) \(Self.list(key.referencedColumns))"
                + (key.onDelete == "NO ACTION" ? "" : " ON DELETE \(key.onDelete)")
                + (key.onUpdate == "NO ACTION" ? "" : " ON UPDATE \(key.onUpdate)")
        }
        return checks + foreignKeys
    }

    private func options() throws -> [String] {
        let words = ["engine": "ENGINE", "charset": "DEFAULT CHARACTER SET", "collation": "COLLATE"]
        // The character set before the collation, which must be one of its own.
        let order = ["engine", "charset", "collation"]
        func place(_ option: TableDescription.Option) -> Int { order.firstIndex(of: option.id) ?? order.count }
        var options = try changes.options.sorted { place($0) < place($1) }.map { option in
            guard let word = words[option.id] else {
                throw Self.refusal("MySQL tables have no \(option.label.lowercased()).")
            }
            return "\(word)=\(option.value)"
        }
        if changes.isCommentChanged { options.append("COMMENT=\(MySQLConnection.string(draft.comment ?? ""))") }
        return options
    }

    /// Triggers of one event run in the order they were made, so those after
    /// one that is made anew are too.
    private func triggers() -> (old: [TableDescription.Trigger], new: [TableDescription.Trigger]) {
        let changed = Set(changes.triggers.changed.map(\.old.name))
        var old = changes.triggers.dropped
        var new: [TableDescription.Trigger] = []
        var events: Set<String> = []
        for item in draft.triggers {
            guard let original = item.original else { continue }
            let event = Self.event(original.definition)
            guard changed.contains(original.name) || events.contains(event) else { continue }
            events.insert(event)
            old.append(original)
            new.append(Self.named(item.value, was: original.name))
        }
        new += draft.triggers.filter { $0.original == nil }.map(\.value)
        return (
            old,
            new.map { trigger in
                var trigger = trigger
                trigger.definition = trigger.definition.trimmingCharacters(in: .whitespacesAndNewlines)
                while trigger.definition.hasSuffix(";") { trigger.definition.removeLast() }
                return trigger
            }
        )
    }

    /// `BEFORE INSERT` and the like.
    private static func event(_ definition: String) -> String {
        definition.range(
            of: #"\b(BEFORE|AFTER)\s+(INSERT|UPDATE|DELETE)\b"#, options: [.regularExpression, .caseInsensitive]
        ).map { definition[$0].uppercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") } ?? ""
    }

    /// With its new name in its statement, where that still says the old one.
    private static func named(_ trigger: TableDescription.Trigger, was old: String) -> TableDescription.Trigger {
        guard trigger.name != old,
            let place = trigger.definition.range(of: "TRIGGER \(quoted(old))", options: .caseInsensitive)
        else { return trigger }
        var trigger = trigger
        trigger.definition.replaceSubrange(place, with: "TRIGGER \(quoted(trigger.name))")
        return trigger
    }
}
