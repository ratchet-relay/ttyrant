import DatabaseDriver
import Foundation

extension SQLServerDriver {
    /// Each statement is a batch of its own: after most errors the server goes on with the rest of a batch, and the driver
    /// sends nothing after a batch that failed. So a failed script never comes to its `COMMIT`.
    public func script(for draft: TableDraft) throws -> TableScript {
        TableScript(statements: try SQLServerTableChange(draft).statements(), isAtomic: true, start: dialect.transactionStart, end: "\nGO\n")
    }

    public func template(creatingTrigger name: String, on table: String) -> String {
        "CREATE TRIGGER \(name) ON \(table) AFTER INSERT AS\nBEGIN\n    SET NOCOUNT ON;\nEND"
    }
}

/// Writes what a draft changes as SQL Server's statements.
///
/// The server refuses to change a column while something rests on it, so an index, a key, a check, a foreign key of the table or a
/// default goes first and is made again after, as it was. What other tables have on it is left to the server to refuse.
private struct SQLServerTableChange {
    private typealias Change<Part: TablePart> = TableChanges.Change<Part>
    private typealias Column = TableDescription.Column

    private let draft: TableDraft
    private let changes: TableChanges
    private let table: String

    /// By their new names. `retyped` have another type or collation, `altered` those and the ones that differ in taking NULL.
    private var retyped: Set<String> = []
    private var altered: Set<String> = []
    /// Those that only got longer, which an index and a check can stay on.
    private var widened: Set<String> = []
    /// Computed ones that are dropped and added again, which loses nothing.
    private var recomputed: Set<String> = []

    private var primaryKey: [Change<TableDescription.Key>] = []
    private var uniqueConstraints: [Change<TableDescription.Key>] = []
    private var checks: [Change<TableDescription.Check>] = []
    private var foreignKeys: [Change<TableDescription.ForeignKey>] = []
    private var indexes: [Change<TableDescription.Index>] = []
    /// Checks and indexes whose SQL names a dropped column, and that nobody changed.
    private var droppedChecks: [TableDescription.Check] = []
    private var droppedIndexes: [TableDescription.Index] = []

    init(_ draft: TableDraft) throws {
        guard draft.table.kind == .table else { throw Self.refusal("A \(draft.table.kind.rawValue) cannot be designed as a table.") }
        self.draft = draft
        changes = try TableChanges(draft)
        table = SQLServerConnection.qualified(draft.table.schema, draft.table.name)
        try readColumns()
        findWhatIsRemade()
    }

    private static func quoted(_ name: String) -> String { SQLServerConnection.bracketed(name) }
    private static func text(_ value: String) -> String { SQLServerDriver.quoted(value, prefix: "N") }
    private static func list(_ names: [String]) -> String { "(" + names.map(quoted).joined(separator: ", ") + ")" }
    private static func refusal(_ message: String) -> DatabaseError { DatabaseError(kind: .query, message: message) }

    func statements() throws -> [String] {
        for option in changes.options where option.id != "filegroup" { throw Self.refusal("SQL Server tables have no \(option.label.lowercased()).") }
        guard draft.original != nil else { return try creation() + triggers() + comments() }
        guard changes.options.isEmpty else {
            throw Self.refusal("The table cannot be moved to another filegroup here: that would build it again.")
        }
        return try drops() + renames() + columnChanges() + additions() + triggers() + comments()
    }

    private func creation() throws -> [String] {
        let columns = changes.columns.added
        guard !columns.isEmpty else { throw Self.refusal("A SQL Server table needs a column.") }
        let constraints = try changes.primaryKey.added.map { try key("PRIMARY KEY", $0, nil) }
            + changes.uniqueConstraints.added.map { try key("UNIQUE", $0, nil) }
            + changes.checks.added.map { check($0, nil) } + changes.foreignKeys.added.map { foreignKey($0, nil) }
        let lines = try columns.map(definition) + constraints
        let space = changes.options.first.map { " ON " + Self.quoted($0.value) } ?? ""
        return ["CREATE TABLE \(table) (\n    \(lines.joined(separator: ",\n    "))\n)\(space)"] + (try indexesToAdd())
            + (try changes.checks.added.filter { !$0.isEnforced }.map { try switchedOff($0.name) })
    }

    // MARK: Finding what is made again

    private mutating func readColumns() throws {
        for change in changes.columns.changed {
            let (old, new) = (change.old, change.new)
            switch (old.generation, new.generation) {
            case (nil, nil), (.identity?, .identity?): break
            case (.expression(let was, _)?, .expression(let now, _)?):
                if was != now || old.isNullable != new.isNullable { recomputed.insert(new.name) }
            case (_, .autoIncrement?): try check(new)
            case (_, .identity?):
                throw Self.refusal("SQL Server cannot make \(old.name) an identity column, as it is there already: add a new column for it.")
            case (.identity?, _):
                throw Self.refusal("SQL Server cannot take the identity away from \(old.name): add a new column, and drop this one.")
            case (_, .expression?), (.expression?, _):
                throw Self.refusal("SQL Server cannot turn \(old.name) into a computed column, or back: drop it and add a new one.")
            case (.autoIncrement?, _): break
            }
            try check(new)
            guard new.generation?.isComputed != true else { continue }
            guard old.attributes == new.attributes else { throw Self.refusal("The properties of \(old.name) cannot be changed here.") }
            if old.type != new.type || old.collation != new.collation {
                if Self.isWider(old, new) { widened.insert(new.name) } else { retyped.insert(new.name) }
                altered.insert(new.name)
            }
            if old.isNullable != new.isNullable { altered.insert(new.name) }
        }
        // Dropping the computed column would be more than was asked for.
        for item in draft.columns {
            guard let original = item.original, !recomputed.contains(item.value.name), case .expression(let expression, _)? = original.generation else { continue }
            let used = changes.columns.changed.first {
                Self.names($0.old.name, in: expression) && ($0.isRenamed || (altered.contains($0.new.name) && !widened.contains($0.new.name)))
            }
            if let used {
                throw Self.refusal(
                    "The computed column \(original.name) uses \(used.old.name), which SQL Server does not let change meanwhile: drop \(original.name), and add it again after.")
            }
        }
    }

    /// Whether an index can stay on a column that changes so.
    private static func isWider(_ old: Column, _ new: Column) -> Bool {
        let capabilities = SQLServerDriver().capabilities
        let (was, now) = (capabilities.parts(of: old.type), capabilities.parts(of: new.type))
        guard was.base == now.base, ["varchar", "nvarchar", "varbinary"].contains(was.base), old.collation == new.collation,
            old.isNullable == new.isNullable, let before = was.length, let after = now.length
        else { return false }
        return after >= before
    }

    private mutating func findWhatIsRemade() {
        guard draft.original != nil else { return }
        let names = changes.columnNames
        let gone = changes.columns.dropped.map(\.name)
        let moved = retyped.union(recomputed)
        let underIndexes = moved.union(altered.subtracting(widened))
        /// Every part that was there, with what it is to be.
        func all<Part: TablePart>(_ items: [TableDraft.Item<Part>], _ list: TableChanges.List<Part>) -> [(change: Change<Part>, isChanged: Bool)] {
            items.compactMap { item in
                guard let original = item.original else { return nil }
                if let change = list.changed.first(where: { $0.old.name == original.name }) { return (change, true) }
                return (Change(old: item.value, new: item.value), false)
            }
        }
        /// Whether SQL, by the names of before, uses a column that is changed.
        func uses(_ sql: String, _ columns: Set<String>) -> Bool {
            draft.columns.contains { item in
                guard let old = item.original?.name else { return false }
                return (columns.contains(item.value.name) || names[old] != nil) && Self.names(old, in: sql)
            }
        }
        func isKeyRemade(_ change: Change<TableDescription.Key>) -> Bool {
            change.differs { $0.comment = nil } || change.old.columns.contains { underIndexes.contains($0) || widened.contains($0) }
        }
        primaryKey = all([draft.primaryKey].compactMap { $0 }, changes.primaryKey).map(\.change).filter(isKeyRemade)
        uniqueConstraints = all(draft.uniqueConstraints, changes.uniqueConstraints).map(\.change).filter(isKeyRemade)

        for (change, _) in all(draft.checks, changes.checks) {
            let isEdited = change.old.expression != change.new.expression
            if !isEdited, gone.contains(where: { Self.names($0, in: change.old.expression) }) {
                droppedChecks.append(change.old)
            } else if change.differs(ignoring: { $0.comment = nil }) || uses(change.old.expression, moved) {
                var change = change
                if !isEdited { change.new.expression = Self.renaming(names, in: change.new.expression) }
                checks.append(change)
            }
        }

        let remadeKeys = (primaryKey + uniqueConstraints).map(\.old.columns).map(Set.init)
        for (change, _) in all(draft.foreignKeys, changes.foreignKeys) {
            let old = change.old
            let isOwn = old.referencedTable == draft.table.name && (old.referencedSchema == nil || old.referencedSchema == draft.table.schema)
            if change.differs(ignoring: { $0.comment = nil }) || old.columns.contains(where: { moved.contains($0) || widened.contains($0) })
                || (isOwn && remadeKeys.contains(Set(old.referencedColumns)))
            {
                foreignKeys.append(change)
            }
        }

        for (change, _) in all(draft.indexes.filter { $0.original?.constraint == nil }, changes.indexes) {
            let (old, new) = (change.old, change.new)
            let columns = old.includedColumns + old.parts.compactMap { if case .column(let name) = $0.term { name } else { nil } }
            let isEdited = old.predicate != new.predicate
            if !isEdited, let predicate = old.predicate, gone.contains(where: { Self.names($0, in: predicate) }) {
                droppedIndexes.append(old)
            } else if change.differs(ignoring: { $0.comment = nil }) || columns.contains(where: underIndexes.contains)
                || old.predicate.map({ uses($0, underIndexes) }) == true
            {
                var change = change
                if !isEdited { change.new.predicate = new.predicate.map { Self.renaming(names, in: $0) } }
                indexes.append(change)
            }
        }
    }

    // MARK: Names in expressions

    /// Where an expression has columns in it. The server writes each in brackets, whatever was typed.
    private static func columns(in sql: String) -> [(name: String, range: NSRange)] {
        let text = sql as NSString
        func character(_ place: Int) -> String { place >= 0 && place < text.length ? text.substring(with: NSRange(location: place, length: 1)) : "" }
        return SQLTokenizer.tokens(in: sql, dialect: .sqlServer).compactMap { token in
            // `[dbo].[f](...)` is a function.
            guard token.kind == .quotedIdentifier, character(token.range.location) == "[", character(token.range.location - 1) != ".",
                ![".", "("].contains(character(NSMaxRange(token.range)))
            else { return nil }
            return (SQLDialect.sqlServer.plainName(text.substring(with: token.range), isQuoted: true), token.range)
        }
    }

    private static func names(_ column: String, in sql: String) -> Bool {
        columns(in: sql).contains { $0.name.lowercased() == column.lowercased() }
    }

    private static func renaming(_ names: [String: String], in sql: String) -> String {
        let names = Dictionary(names.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        let text = NSMutableString(string: sql)
        for column in columns(in: sql).reversed() {
            if let new = names[column.name.lowercased()] { text.replaceCharacters(in: column.range, with: quoted(new)) }
        }
        return text as String
    }

    // MARK: Taking away and renaming

    private func isRemade(_ change: Change<TableDescription.Trigger>) -> Bool {
        change.old.definition != change.new.definition
    }

    /// What rests on something goes before it.
    private func drops() throws -> [String] {
        func dropping(constraints: [String]) -> [String] { constraints.map { "ALTER TABLE \(table) DROP CONSTRAINT \(Self.quoted($0))" } }
        var statements = (changes.triggers.dropped + changes.triggers.changed.filter(isRemade).map(\.old)).map {
            "DROP TRIGGER \(SQLServerConnection.qualified(draft.table.schema, $0.name))"
        }
        statements += dropping(constraints: (changes.foreignKeys.dropped + foreignKeys.map(\.old)).map(\.name))
        statements += dropping(constraints: (changes.checks.dropped + droppedChecks + checks.map(\.old)).map(\.name))
        // Backwards: the clustered one is the first, and an XML index rests on the one before it.
        let gone = Set((changes.indexes.dropped + droppedIndexes + indexes.map(\.old)).map(\.name))
        statements += (draft.original?.indexes ?? []).reversed().filter { $0.constraint == nil && gone.contains($0.name) }.map {
            "DROP INDEX \(Self.quoted($0.name)) ON \(table)"
        }
        statements += dropping(constraints: (changes.uniqueConstraints.dropped + uniqueConstraints.map(\.old)).map(\.name))
        statements += dropping(constraints: (changes.primaryKey.dropped + primaryKey.map(\.old)).map(\.name))
        statements += dropping(constraints: try defaultsToDrop())
        let columns = changes.columns.dropped + changes.columns.changed.filter { recomputed.contains($0.new.name) }.map(\.old)
        // A column computed from another goes first.
        statements += (columns.filter { $0.generation?.isComputed == true } + columns.filter { $0.generation?.isComputed != true }).map {
            "ALTER TABLE \(table) DROP COLUMN \(Self.quoted($0.name))"
        }
        return statements
    }

    private func isDefaultRemade(_ change: Change<Column>) -> Bool {
        change.old.defaultValue != change.new.defaultValue || retyped.contains(change.new.name)
    }

    private func defaultsToDrop() throws -> [String] {
        try (changes.columns.dropped + changes.columns.changed.filter(isDefaultRemade).map(\.old)).filter { $0.defaultValue != nil }.map {
            guard let name = $0.defaultName else { throw Self.refusal("The default of \($0.name) has a name this login may not see, so it cannot be dropped.") }
            return name
        }
    }

    private func renames() throws -> [String] {
        func rename(_ pairs: [(old: String, new: String)], _ kind: String, _ path: (String) -> String) throws -> [String] {
            try TableChanges.renames(pairs).map { step in
                // The procedure would cut it, and say nothing.
                guard step.new.utf16.count <= SQLServerDriver.longestName else {
                    throw Self.refusal("The name \(step.new) is too long: SQL Server takes \(SQLServerDriver.longestName) characters.")
                }
                return "EXEC sp_rename \(Self.text(path(step.old))), \(Self.text(step.new)), N'\(kind)'"
            }
        }
        func pairs<Part: TablePart>(_ list: TableChanges.List<Part>, but remade: [String]) -> [(old: String, new: String)] {
            list.changed.filter { $0.isRenamed && !remade.contains($0.old.name) }.map { ($0.old.name, $0.new.name) }
        }
        let own = pairs(changes.primaryKey, but: primaryKey.map(\.old.name)) + pairs(changes.uniqueConstraints, but: uniqueConstraints.map(\.old.name))
            + pairs(changes.checks, but: checks.map(\.old.name)) + pairs(changes.foreignKeys, but: foreignKeys.map(\.old.name))
            + pairs(changes.triggers, but: changes.triggers.changed.filter(isRemade).map(\.old.name))
        let columns = changes.columns.changed.filter { recomputed.contains($0.new.name) }.map(\.old.name)
        return try rename(pairs(changes.columns, but: columns), "COLUMN") { table + "." + Self.quoted($0) }
            + rename(own, "OBJECT") { SQLServerConnection.qualified(draft.table.schema, $0) }
            + rename(pairs(changes.indexes, but: indexes.map(\.old.name)), "INDEX") { table + "." + Self.quoted($0) }
    }

    // MARK: Columns

    private func check(_ column: Column) throws {
        if column.generation == .autoIncrement { throw Self.refusal("SQL Server has no AUTO_INCREMENT: make \(column.name) an identity column.") }
        if column.onUpdate != nil { throw Self.refusal("SQL Server has no ON UPDATE for a column: \(column.name) needs a trigger.") }
    }

    private func definition(_ column: Column) throws -> String {
        try check(column)
        let name = Self.quoted(column.name)
        if case .expression(let expression, let isStored)? = column.generation {
            return "\(name) AS (\(expression))" + (isStored ? " PERSISTED" + (column.isNullable ? "" : " NOT NULL") : "")
        }
        var words = [name, column.type]
        if let collation = column.collation { words.append("COLLATE \(collation)") }
        if let attributes = column.attributes { words.append(attributes) }
        if case .identity? = column.generation { words.append("IDENTITY(1,1)") }
        words.append(column.isNullable ? "NULL" : "NOT NULL")
        if column.generation == nil, let value = column.defaultValue { words.append("DEFAULT \(value)") }
        return words.joined(separator: " ")
    }

    /// One statement for each, as `ALTER COLUMN` takes one.
    private func columnChanges() throws -> [String] {
        try changes.columns.changed.compactMap { change in
            let (old, new) = (change.old, change.new)
            let name = Self.quoted(new.name)
            if case .expression(_, let was)? = old.generation, case .expression(_, let now)? = new.generation {
                guard was != now, !recomputed.contains(new.name) else { return nil }
                return "ALTER TABLE \(table) ALTER COLUMN \(name) \(now ? "ADD" : "DROP") PERSISTED"
            }
            guard altered.contains(new.name) else { return nil }
            var words = [name, new.type]
            if let collation = new.collation { words.append("COLLATE \(collation)") }
            // Left out, the server takes away a mask and SPARSE, and says nothing.
            if let attributes = new.attributes {
                guard !["COLUMN_SET", "ENCRYPTED WITH", "GENERATED ALWAYS"].contains(where: attributes.contains) else {
                    throw Self.refusal("The type of \(old.name) cannot be changed here, as it is \(attributes).")
                }
                // That one stays by itself, and cannot be said here.
                let kept = attributes.hasSuffix("ROWGUIDCOL") ? String(attributes.dropLast("ROWGUIDCOL".count)).trimmingCharacters(in: .whitespaces) : attributes
                if !kept.isEmpty { words.append(kept) }
            }
            return "ALTER TABLE \(table) ALTER COLUMN \(words.joined(separator: " ")) \(new.isNullable ? "NULL" : "NOT NULL")"
        }
    }

    private func additions() throws -> [String] {
        let columns = changes.columns.added + changes.columns.changed.filter { recomputed.contains($0.new.name) }.map(\.new)
        var statements: [String] = []
        if !columns.isEmpty {
            statements.append("ALTER TABLE \(table) ADD" + (columns.count == 1 ? " " : "\n    ") + (try columns.map(definition)).joined(separator: ",\n    "))
        }
        for change in changes.columns.changed where isDefaultRemade(change) {
            guard change.new.generation == nil, let value = change.new.defaultValue else { continue }
            let name = change.old.defaultValue == nil ? nil : change.old.defaultName
            statements.append("ALTER TABLE \(table) ADD \(Self.named(name ?? ""))DEFAULT \(value) FOR \(Self.quoted(change.new.name))")
        }
        func add(_ constraint: String, isEnforced: Bool = true) { statements.append("ALTER TABLE \(table) \(isEnforced ? "" : "WITH NOCHECK ")ADD \(constraint)") }
        for change in primaryKey { add(try key("PRIMARY KEY", change.new, change.old)) }
        for new in changes.primaryKey.added { add(try key("PRIMARY KEY", new, nil)) }
        for change in uniqueConstraints { add(try key("UNIQUE", change.new, change.old)) }
        for new in changes.uniqueConstraints.added { add(try key("UNIQUE", new, nil)) }
        // Before the foreign keys: one to the table itself may rest on a unique index.
        statements += try indexesToAdd()
        for (new, old) in checks.map({ ($0.new, Optional($0.old)) }) + changes.checks.added.map({ ($0, nil) }) {
            add(check(new, old), isEnforced: new.isEnforced)
            if !new.isEnforced { statements.append(try switchedOff(new.name)) }
        }
        for (new, old) in foreignKeys.map({ ($0.new, Optional($0.old)) }) + changes.foreignKeys.added.map({ ($0, nil) }) {
            add(foreignKey(new, old), isEnforced: new.isEnforced)
            if !new.isEnforced { statements.append(try switchedOff(new.name)) }
        }
        return statements
    }

    // MARK: Constraints

    /// Without a name the server gives one.
    private static func named(_ name: String) -> String { name.isEmpty ? "" : "CONSTRAINT \(quoted(name)) " }

    private func switchedOff(_ name: String) throws -> String {
        guard !name.isEmpty else { throw Self.refusal("A constraint that is switched off needs a name.") }
        return "ALTER TABLE \(table) NOCHECK CONSTRAINT \(Self.quoted(name))"
    }

    /// Its index says more than the key does: the order of its columns, and how it is kept.
    private func key(_ kind: String, _ new: TableDescription.Key, _ old: TableDescription.Key?) throws -> String {
        guard let index = old.flatMap(changes.index(enforcing:)) else {
            // A primary key is clustered unless it is told not to be, and a table has one such index.
            let isTaken = kind == "PRIMARY KEY" && draft.indexes.contains { $0.value.constraint == nil && $0.value.method.hasPrefix("clustered") }
            return Self.named(new.name) + kind + (isTaken ? " NONCLUSTERED " : " ") + Self.list(new.columns)
        }
        let columns = new.columns.map { column in
            Self.quoted(column) + (index.parts.contains { $0.term == .column(column) && $0.isDescending } ? " DESC" : "")
        }
        return Self.named(new.name) + "\(kind) \(index.method.uppercased()) (\(columns.joined(separator: ", ")))" + (index.attributes.map { " " + $0 } ?? "")
    }

    private func check(_ new: TableDescription.Check, _ old: TableDescription.Check?) -> String {
        let isLocal = old?.definition?.hasPrefix("CHECK NOT FOR REPLICATION ") == true
        return Self.named(new.name) + "CHECK \(isLocal ? "NOT FOR REPLICATION " : "")(\(new.expression))"
    }

    private func foreignKey(_ new: TableDescription.ForeignKey, _ old: TableDescription.ForeignKey?) -> String {
        Self.named(new.name) + "FOREIGN KEY \(Self.list(new.columns)) REFERENCES "
            + "\(SQLServerConnection.qualified(new.referencedSchema, new.referencedTable)) \(Self.list(new.referencedColumns))"
            + (new.onDelete == "NO ACTION" ? "" : " ON DELETE \(new.onDelete)") + (new.onUpdate == "NO ACTION" ? "" : " ON UPDATE \(new.onUpdate)")
            + (old?.definition?.hasSuffix(" NOT FOR REPLICATION") == true ? " NOT FOR REPLICATION" : "")
    }

    // MARK: Indexes

    /// The clustered one first, as the others are built again when it is made.
    private func indexesToAdd() throws -> [String] {
        let all = indexes.map { ($0.new, Optional($0.old)) } + changes.indexes.added.map { ($0, nil) }
        func isClustered(_ index: TableDescription.Index) -> Bool { index.method.hasPrefix("clustered") }
        return try (all.filter { isClustered($0.0) } + all.filter { !isClustered($0.0) }).flatMap { new, old in
            [try index(new, old)] + (new.isInUse ? [] : ["ALTER INDEX \(Self.quoted(new.name)) ON \(table) DISABLE"])
        }
    }

    private func index(_ new: TableDescription.Index, _ old: TableDescription.Index?) throws -> String {
        guard !new.name.isEmpty else { throw Self.refusal("SQL Server needs a name for every index.") }
        guard !new.parts.contains(where: { $0.prefixLength != nil }) else { throw Self.refusal("SQL Server has no index on the start of a column.") }
        let columns = try new.parts.map { part in
            guard case .column(let name) = part.term else {
                throw Self.refusal("SQL Server has no index on an expression: add a computed column, and index that.")
            }
            return Self.quoted(name) + (part.isDescending ? " DESC" : "")
        }.joined(separator: ", ")
        // An XML index and its like are only made again as they were.
        let isPlain = ["clustered", "nonclustered"].contains(new.method)
        let isOrdered = old?.definition?.contains(" ORDER (") == true
        guard isPlain || (new.method == "nonclustered columnstore" && !isOrdered) else {
            guard let old, old == new, let definition = old.definition, changes.columnNames.isEmpty else {
                throw Self.refusal("The \(new.method) index \(new.name) cannot be changed or made again here: drop it first, and make it again in a query.")
            }
            return definition
        }
        var sql = "CREATE \(new.isUnique ? "UNIQUE " : "")\(new.method.uppercased()) INDEX \(Self.quoted(new.name)) ON \(table) (\(columns))"
        if !new.includedColumns.isEmpty { sql += " INCLUDE \(Self.list(new.includedColumns))" }
        if let predicate = new.predicate { sql += " WHERE \(predicate)" }
        // Those of another kind of index may not suit this one.
        let isAlike = old.map { $0.method == new.method || ["clustered", "nonclustered"].contains($0.method) && isPlain } ?? true
        if isAlike, var attributes = new.attributes {
            if !new.isUnique {
                for option in ["IGNORE_DUP_KEY = ON, ", ", IGNORE_DUP_KEY = ON", "WITH (IGNORE_DUP_KEY = ON)"] {
                    attributes = attributes.replacingOccurrences(of: option, with: "")
                }
            }
            if !attributes.isEmpty { sql += " " + attributes.trimmingCharacters(in: .whitespaces) }
        }
        return sql
    }

    // MARK: Triggers and comments

    private func triggers() -> [String] {
        let made = changes.triggers.changed.filter(isRemade).map(\.new) + changes.triggers.added
        let switched = changes.triggers.changed.filter { !isRemade($0) && $0.old.isEnabled != $0.new.isEnabled }.map(\.new)
        return made.flatMap { trigger in
            trigger.settings.map(\.before) + [trigger.definition.withoutLastSemicolon.trimmingCharacters(in: .whitespacesAndNewlines)]
                + trigger.settings.map(\.after)
        } + (made.filter { !$0.isEnabled } + switched).map {
            "\($0.isEnabled ? "ENABLE" : "DISABLE") TRIGGER \(SQLServerConnection.qualified(draft.table.schema, $0.name)) ON \(table)"
        }
    }

    /// The table's schema has to be named here.
    private func comments() throws -> [String] {
        var statements: [String] = []
        func say(_ level: (kind: String, name: String)?, _ had: String?, _ comment: String?) throws {
            guard had != comment else { return }
            guard let schema = draft.table.schema else { throw Self.refusal("A comment needs the schema of its table.") }
            if let level, level.name.isEmpty { throw Self.refusal("What has a comment needs a name.") }
            let procedure = had == nil ? "add" : comment == nil ? "drop" : "update"
            let place = [("SCHEMA", schema), ("TABLE", draft.table.name)] + (level.map { [($0.kind, $0.name)] } ?? [])
            statements.append(
                "EXEC sys.sp_\(procedure)extendedproperty N'MS_Description', " + (comment.map { Self.text($0) + ", " } ?? "")
                    + place.map { "'\($0.0)', \(Self.text($0.1))" }.joined(separator: ", "))
        }
        /// One made again has lost the comment it had.
        func all<Part: TablePart>(
            _ kind: String, _ list: TableChanges.List<Part>, remade: [Change<Part>], _ comment: (Part) -> String?
        ) throws {
            let names = Set(remade.map(\.old.name))
            for change in remade { try say((kind, change.new.name), nil, comment(change.new)) }
            for change in list.changed where !names.contains(change.old.name) { try say((kind, change.new.name), comment(change.old), comment(change.new)) }
            for part in list.added { try say((kind, part.name), nil, comment(part)) }
        }
        try say(nil, draft.original?.comment, draft.comment)
        try all("COLUMN", changes.columns, remade: changes.columns.changed.filter { recomputed.contains($0.new.name) }, \.comment)
        try all("CONSTRAINT", changes.primaryKey, remade: primaryKey, \.comment)
        try all("CONSTRAINT", changes.uniqueConstraints, remade: uniqueConstraints, \.comment)
        // The index of a key made again is new too.
        for change in primaryKey + uniqueConstraints { try say(("INDEX", change.new.name), nil, changes.index(enforcing: change.old)?.comment) }
        try all("CONSTRAINT", changes.checks, remade: checks, \.comment)
        try all("CONSTRAINT", changes.foreignKeys, remade: foreignKeys, \.comment)
        try all("INDEX", changes.indexes, remade: indexes, \.comment)
        try all("TRIGGER", changes.triggers, remade: changes.triggers.changed.filter(isRemade), \.comment)
        return statements
    }
}

extension TableDescription.Column.Generation {
    fileprivate var isComputed: Bool { if case .expression = self { true } else { false } }
}
