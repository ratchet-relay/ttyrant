import DatabaseDriver
import Foundation

extension SQLServerDriver {
    /// Each statement is a batch of its own: after most errors the server goes on with the rest of a batch, and the driver
    /// sends nothing after a batch that failed. So a failed script never comes to its `COMMIT`.
    public func script(for draft: TableDraft) throws -> TableScript {
        let change = try SQLServerTableChange(draft)
        return TableScript(
            statements: try change.statements(), isAtomic: true, start: dialect.transactionStart, end: "\nGO\n", warnings: change.warnings)
    }

    /// The kinds of a `TableDescription.Detail`.
    enum Details {
        /// The login may not see all of the table.
        static let hidden = "hidden"
        /// The database's own collation.
        static let collation = "collation"
        /// A check or a foreign key whose rows were not all checked.
        static let untrusted = "untrusted"
        /// An index whose partitions are not all compressed alike.
        static let compression = "compression"
        /// A default or a rule made by itself, and bound to a column.
        static let bound = "bound"
        static let permission = "permission"
        static let property = "property"
        static let statistics = "statistics"
    }

    /// What a statement calls the columns the server gives a graph table. They take no brackets.
    static let graphColumns: Set<String> = ["$node_id", "$edge_id", "$from_id", "$to_id"]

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
    /// Those that no longer take NULL. An index can stay on one that begins to.
    private var tightened: Set<String> = []
    /// Computed ones that are no longer stored.
    private var unstored: Set<String> = []
    /// Computed ones that are dropped and added again. What the server has on them is given back.
    private var recomputed: Set<String> = []

    private var primaryKey: [Change<TableDescription.Key>] = []
    private var uniqueConstraints: [Change<TableDescription.Key>] = []
    private var checks: [Change<TableDescription.Check>] = []
    private var foreignKeys: [Change<TableDescription.ForeignKey>] = []
    private var indexes: [Change<TableDescription.Index>] = []
    /// Checks and indexes whose SQL names a dropped column, and that nobody changed.
    private var droppedChecks: [TableDescription.Check] = []
    private var droppedIndexes: [TableDescription.Index] = []
    /// Checks and foreign keys that rows may break which are there already, as they were never checked.
    private var unchecked: Set<String> = []
    /// Statistics that go, each with what it is to be after, if anything.
    private var statistics: [(old: TableDescription.Detail, new: TableDescription.Detail?)] = []
    private(set) var warnings: [String] = []

    init(_ draft: TableDraft) throws {
        guard draft.table.kind == .table else { throw Self.refusal("A \(draft.table.kind.rawValue) cannot be designed as a table.") }
        if let reason = draft.original?.fixedReason { throw Self.refusal(reason) }
        self.draft = draft
        changes = try TableChanges(draft)
        table = SQLServerConnection.qualified(draft.table.schema, draft.table.name)
        try readColumns()
        findWhatIsRemade()
        try findWhatIsLost()
    }

    /// Whether the database takes `a` and `A` for two names.
    private var mindsCase: Bool {
        guard let collation = details(SQLServerDriver.Details.collation).first?.part.uppercased() else { return false }
        return collation.contains("_CS") || collation.contains("_BIN")
    }
    private func folded(_ name: String) -> String { mindsCase ? name : name.lowercased() }

    /// The columns the server gives a graph table take no brackets.
    private func columnName(_ name: String) -> String {
        SQLServerDriver.graphColumns.contains(name) && !draft.columns.contains { $0.value.name == name } ? name : Self.quoted(name)
    }

    private func details(_ kind: String) -> [TableDescription.Detail] { draft.original?.details.filter { $0.kind == kind } ?? [] }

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
        // One to the table itself may rest on an index that is made after.
        let (own, others) = (changes.foreignKeys.added.filter(isOwn), changes.foreignKeys.added.filter { !isOwn($0) })
        let constraints = try changes.primaryKey.added.map { try key("PRIMARY KEY", $0, nil) }
            + changes.uniqueConstraints.added.map { try key("UNIQUE", $0, nil) }
            + changes.checks.added.map { check($0, nil) } + others.map { foreignKey($0, nil) }
        let lines = try columns.map { try definition($0) } + constraints
        let space = changes.options.first.map { " ON " + Self.quoted($0.value) } ?? ""
        return ["CREATE TABLE \(table) (\n    \(lines.joined(separator: ",\n    "))\n)\(space)"] + (try indexesToAdd())
            + own.map { "ALTER TABLE \(table) ADD \(foreignKey($0, nil))" }
            + (try (changes.checks.added.filter { !$0.isEnforced }.map(\.name) + changes.foreignKeys.added.filter { !$0.isEnforced }.map(\.name))
                .map(switchedOff)) + changes.indexes.added.filter { !$0.isInUse }.map { disabled($0.name) }
    }

    private func isOwn(_ key: TableDescription.ForeignKey) -> Bool {
        key.referencedTable == draft.table.name && (key.referencedSchema == nil || key.referencedSchema == draft.table.schema)
    }

    // MARK: Finding what is made again

    private mutating func readColumns() throws {
        for change in changes.columns.changed {
            let (old, new) = (change.old, change.new)
            switch (old.generation, new.generation) {
            case (nil, nil), (.identity?, .identity?): break
            case (.expression(let was, let wasStored)?, .expression(let now, let isStored)?):
                guard isStored || old.isNullable == new.isNullable else { throw Self.unstoredNullability(new) }
                // The server renames no computed column.
                if change.isRenamed || was != now || old.isNullable != new.isNullable || old.type != new.type || old.collation != new.collation {
                    recomputed.insert(new.name)
                } else if wasStored, !isStored {
                    unstored.insert(new.name)
                }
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
            if old.isNullable, !new.isNullable { tightened.insert(new.name) }
        }
        for column in changes.columns.added {
            if case .expression(_, false)? = column.generation, !column.isNullable { throw Self.unstoredNullability(column) }
        }
        // Dropping the computed column would be more than was asked for.
        for item in draft.columns {
            guard let original = item.original, !recomputed.contains(item.value.name), case .expression(let expression, _)? = original.generation else { continue }
            let used = changes.columns.changed.first {
                names($0.old.name, in: expression) && ($0.isRenamed || altered.contains($0.new.name))
            }
            if let used {
                throw Self.refusal(
                    "The computed column \(original.name) uses \(used.old.name), which SQL Server does not let change meanwhile: drop \(original.name), and add it again after.")
            }
        }
    }

    private static func unstoredNullability(_ column: Column) -> DatabaseError {
        refusal("Whether \(column.name) takes NULL follows from its expression: only a computed column that is stored can say so.")
    }

    /// Whether an index can stay on a column that changes so.
    private static func isWider(_ old: Column, _ new: Column) -> Bool {
        let capabilities = SQLServerDriver().capabilities
        let (was, now) = (capabilities.parts(of: old.type), capabilities.parts(of: new.type))
        guard was.base == now.base, ["varchar", "nvarchar", "varbinary"].contains(was.base), old.collation == new.collation,
            old.isNullable == new.isNullable || new.isNullable, let before = was.length, let after = now.length
        else { return false }
        return after >= before
    }

    private mutating func findWhatIsRemade() {
        guard draft.original != nil else { return }
        let names = changes.columnNames
        let gone = changes.columns.dropped.map(\.name)
        let moved = retyped.union(recomputed).union(unstored)
        let underIndexes = moved.union(tightened)
        // A condition holds a column more tightly than a key does.
        let underConditions = moved.union(altered)
        let untrusted = Set(details(SQLServerDriver.Details.untrusted).map(\.part))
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
                return (columns.contains(item.value.name) || names[old] != nil) && self.names(old, in: sql)
            }
        }
        func isKeyRemade(_ change: Change<TableDescription.Key>) -> Bool {
            change.differs { $0.comment = nil } || change.old.columns.contains { underIndexes.contains($0) || widened.contains($0) }
        }
        primaryKey = all([draft.primaryKey].compactMap { $0 }, changes.primaryKey).map(\.change).filter(isKeyRemade)
        let allUnique = all(draft.uniqueConstraints, changes.uniqueConstraints).map(\.change)
        uniqueConstraints = allUnique.filter(isKeyRemade)

        for (change, _) in all(draft.checks, changes.checks) {
            let isEdited = change.old.expression != change.new.expression
            if !isEdited, gone.contains(where: { self.names($0, in: change.old.expression) }) {
                droppedChecks.append(change.old)
            } else if change.differs(ignoring: { $0.comment = nil }) || uses(change.old.expression, moved) {
                var change = change
                if !isEdited { change.new.expression = renaming(names, in: change.new.expression) }
                if !isEdited, untrusted.contains(change.old.name) { unchecked.insert(change.old.name) }
                checks.append(change)
            }
        }

        let allIndexes = all(draft.indexes.filter { $0.original?.constraint == nil }, changes.indexes).map(\.change)
        for change in allIndexes {
            let (old, new) = (change.old, change.new)
            let columns = old.includedColumns + old.parts.compactMap { if case .column(let name) = $0.term { name } else { nil } }
            let isEdited = old.predicate != new.predicate
            if !isEdited, let predicate = old.predicate, gone.contains(where: { self.names($0, in: predicate) }) {
                droppedIndexes.append(old)
            } else if change.differs(ignoring: { $0.comment = nil }) || columns.contains(where: underIndexes.contains)
                || old.predicate.map({ uses($0, underConditions) }) == true
            {
                var change = change
                if !isEdited { change.new.predicate = new.predicate.map { renaming(names, in: $0) } }
                indexes.append(change)
            }
        }
        func addIndexes(_ isWanted: (TableDescription.Index) -> Bool) {
            let known = Set((indexes.map(\.old) + droppedIndexes).map(\.name))
            for var change in allIndexes where isWanted(change.old) && !known.contains(change.old.name) {
                if change.old.predicate == change.new.predicate { change.new.predicate = change.new.predicate.map { renaming(names, in: $0) } }
                indexes.append(change)
            }
        }
        // Those rest on the primary key, whatever it is made of.
        if !primaryKey.isEmpty || !changes.primaryKey.dropped.isEmpty && !changes.primaryKey.added.isEmpty {
            addIndexes { ["xml", "spatial"].contains($0.method) }
        }
        // The server builds all others again along with the clustered one, and so switches on those that are off.
        func isClustered(_ index: TableDescription.Index?) -> Bool { index?.method.hasPrefix("clustered") == true }
        let keys = (primaryKey + uniqueConstraints).map(\.old) + changes.primaryKey.dropped + changes.uniqueConstraints.dropped
        let touched = indexes.flatMap { [$0.old, $0.new] } + droppedIndexes + changes.indexes.dropped + changes.indexes.added
        if !changes.primaryKey.added.isEmpty || keys.contains(where: { isClustered(changes.index(enforcing: $0)) }) || touched.contains(where: isClustered) {
            addIndexes { !$0.isInUse }
            let known = Set(uniqueConstraints.map(\.old.name))
            uniqueConstraints += allUnique.filter { !known.contains($0.old.name) && changes.index(enforcing: $0.old)?.isInUse == false }
        }

        let remadeKeys = (primaryKey + uniqueConstraints).map { Set($0.old.columns) }
            + indexes.map(\.old).filter(\.isUnique).map { index in
                Set(index.parts.compactMap { if case .column(let name) = $0.term { name } else { nil } })
            }
        for (change, _) in all(draft.foreignKeys, changes.foreignKeys) {
            let old = change.old
            if change.differs(ignoring: { $0.comment = nil }) || old.columns.contains(where: { moved.contains($0) || widened.contains($0) })
                || (isOwn(old) && (remadeKeys.contains(Set(old.referencedColumns)) || old.referencedColumns.contains { moved.contains($0) || widened.contains($0) }))
            {
                foreignKeys.append(change)
                if untrusted.contains(old.name), !change.differs(ignoring: { $0.comment = nil }) { unchecked.insert(old.name) }
            }
        }

        for old in details(SQLServerDriver.Details.statistics) {
            let condition = old.values["filter_definition"]
            var new = old
            new.columns = old.columns.map { names[$0] ?? $0 }
            new.values["filter_definition"] = condition.map { renaming(names, in: $0) }
            if gone.contains(where: { name in old.columns.contains(name) || condition.map { self.names(name, in: $0) } == true }) {
                statistics.append((old, nil))
            } else if new.columns.contains(where: underIndexes.contains) || condition.map({ uses($0, underConditions) }) == true {
                statistics.append((old, new))
            }
        }
    }

    private mutating func findWhatIsLost() throws {
        let mixed = Set(details(SQLServerDriver.Details.compression).map(\.part))
        let remade = indexes.map(\.old) + (primaryKey + uniqueConstraints).compactMap { changes.index(enforcing: $0.old) }
        if let index = remade.first(where: { mixed.contains($0.name) }) {
            throw Self.refusal(
                "\(index.name) would have to be made again, and its partitions are not compressed alike, which would be lost: change it in a query.")
        }
        if !details(SQLServerDriver.Details.hidden).isEmpty {
            if let name = recomputed.sorted().first {
                throw Self.refusal("\(name) would have to be made again, and this login may not see who has permissions on it, which would be lost.")
            }
            if !(remade.isEmpty && checks.isEmpty && foreignKeys.isEmpty) {
                warnings.append("This login may not see all of the table: what it does not see of a part that is made again is lost.")
            }
        }
        let own = details(SQLServerDriver.Details.collation).first?.part
        let capabilities = SQLServerDriver().capabilities
        for change in changes.columns.changed where retyped.contains(change.new.name) {
            let (before, after) = (capabilities.parts(of: change.old.type), capabilities.parts(of: change.new.type))
            if Self.losesDigits(before, after) {
                warnings.append("\(change.new.name) keeps less of each value as \(change.new.type): what is there is rounded or cut off.")
            }
            let (was, now) = (before.base, after.base)
            let isOneByte = ["char", "varchar", "text"].contains
            guard isOneByte(now), ["nchar", "nvarchar", "ntext"].contains(was) || isOneByte(was) && change.old.collation != change.new.collation,
                (change.new.collation ?? own)?.uppercased().contains("UTF8") != true
            else { continue }
            warnings.append("\(change.new.name) cannot hold every character: those its new type or collation lacks turn into question marks.")
        }
    }

    /// Whether numbers lose decimals, or times their date, their offset or a part of a second. The server says nothing of it.
    private static func losesDigits(_ old: ColumnTypeParts, _ new: ColumnTypeParts) -> Bool {
        func decimals(_ type: ColumnTypeParts) -> Int? {
            switch type.base {
            case "bit": -1
            case "tinyint", "smallint", "int", "bigint": 0
            case "decimal", "numeric": type.decimals ?? 0
            case "money", "smallmoney": 4
            case "real": 998
            // Of up to 24 bits it is a real.
            case "float": type.length.map { $0 <= 24 } == true ? 998 : 999
            default: nil
            }
        }
        if let before = decimals(old), let after = decimals(new) { return after < before }
        /// The digits of its seconds, and whether it has a date and an offset.
        func time(_ type: ColumnTypeParts) -> (digits: Int, hasDate: Bool, hasOffset: Bool)? {
            switch type.base {
            case "date": (-2, true, false)
            case "smalldatetime": (-1, true, false)
            case "datetime": (3, true, false)
            case "datetime2": (type.length ?? 7, true, false)
            case "datetimeoffset": (type.length ?? 7, true, true)
            case "time": (type.length ?? 7, false, false)
            default: nil
            }
        }
        guard let before = time(old), let after = time(new) else { return false }
        return after.digits < before.digits || before.hasDate && !after.hasDate || before.hasOffset && !after.hasOffset
    }

    // MARK: Names in expressions

    /// Where an expression has columns in it. The server writes each name in brackets, whatever was typed, that of a type too.
    private func columns(in sql: String) -> [(name: String, range: NSRange)] {
        let text = sql as NSString
        func character(_ place: Int) -> String { place >= 0 && place < text.length ? text.substring(with: NSRange(location: place, length: 1)) : "" }
        // `[t].[a]` is one chain.
        var chains: [[(name: String, range: NSRange)]] = []
        for token in SQLTokenizer.tokens(in: sql, dialect: .sqlServer) where token.kind == .quotedIdentifier && character(token.range.location) == "[" {
            let part = (name: SQLDialect.sqlServer.plainName(text.substring(with: token.range), isQuoted: true), range: token.range)
            if let last = chains.last?.last, NSMaxRange(last.range) + 1 == token.range.location, character(token.range.location - 1) == "." {
                chains[chains.count - 1].append(part)
            } else {
                chains.append([part])
            }
        }
        let known = Dictionary((draft.original?.columns ?? []).map { (folded($0.name), $0.type) }, uniquingKeysWith: { $1 })
        return chains.compactMap { chain in
            let (start, end) = (chain[0].range.location, NSMaxRange(chain[chain.count - 1].range))
            let before = text.substring(to: start).uppercased()
            // A type, and what is called on one or on a value.
            guard !["CONVERT(", " AS "].contains(where: before.hasSuffix), character(start - 1) != ".", character(start - 1) != ":", character(end) != ":"
            else { return nil }
            let names = chain.map { folded($0.name) }
            let table = folded(draft.table.name)
            if names.count > 2, names[0] == draft.table.schema.map(folded), names[1] == table, known[names[2]] != nil { return chain[2] }
            if names.count > 1, names[0] == table, known[names[1]] != nil { return chain[1] }
            if character(end) == "(" {
                // `[dbo].[f](...)` is a function, and `[place].[STAsText]()` one of the column's.
                let type = known[names[0]]
                guard chain.count > 1, let type, type.hasPrefix("[") || ["geography", "geometry", "hierarchyid", "xml"].contains(where: type.hasPrefix) else { return nil }
            }
            return chain[0]
        }
    }

    private func names(_ column: String, in sql: String) -> Bool {
        columns(in: sql).contains { folded($0.name) == folded(column) }
    }

    /// The same for `ON [scheme]([column])`, the only names there are in where an index is kept.
    private func placed(_ attributes: String) -> String {
        let names = SQLTokenizer.tokens(in: attributes, dialect: .sqlServer).filter { $0.kind == .quotedIdentifier }.dropFirst()
        let text = NSMutableString(string: attributes)
        for token in names.reversed() {
            let name = SQLDialect.sqlServer.plainName(text.substring(with: token.range), isQuoted: true)
            if let new = changes.columnNames[name] { text.replaceCharacters(in: token.range, with: Self.quoted(new)) }
        }
        return text as String
    }

    private func renaming(_ names: [String: String], in sql: String) -> String {
        let names = Dictionary(names.map { (folded($0.key), $0.value) }, uniquingKeysWith: { $1 })
        let text = NSMutableString(string: sql)
        for column in columns(in: sql).reversed() {
            if let new = names[folded(column.name)] { text.replaceCharacters(in: column.range, with: Self.quoted(new)) }
        }
        return text as String
    }

    /// What is inside of an expression that only converts to `type`, so that another type does not go around it and keep its limits.
    private static func unwrapped(_ expression: String, from type: String) -> String? {
        let (text, start) = (expression as NSString, "CONVERT(")
        guard expression.uppercased().hasPrefix(start), expression.hasSuffix(")") else { return nil }
        let quoted = SQLTokenizer.tokens(in: expression, dialect: .sqlServer).filter { [.string, .comment, .quotedIdentifier].contains($0.kind) }.map(\.range)
        var (depth, comma) = (0, nil as Int?)
        for place in start.utf16.count..<(text.length - 1) where !quoted.contains(where: { NSLocationInRange(place, $0) }) {
            switch text.character(at: place) {
            case 0x28: depth += 1
            case 0x29: depth -= 1
            case 0x2C where depth == 0:
                // A third is a style.
                guard comma == nil else { return nil }
                comma = place
            default: break
            }
            guard depth >= 0 else { return nil }
        }
        guard depth == 0, let comma else { return nil }
        func plain(_ type: String) -> String { type.lowercased().filter { !"[] ".contains($0) } }
        guard plain(text.substring(with: NSRange(location: start.utf16.count, length: comma - start.utf16.count))) == plain(type) else { return nil }
        return SQLServerTableWriter.bare(text.substring(with: NSRange(location: comma + 1, length: text.length - comma - 2)))
    }

    /// A computed column to add again. An expression nobody edited follows the columns it uses, and gives way to another type.
    private func remade(_ change: Change<Column>) -> Column {
        var column = change.new
        guard case .expression(let was, _)? = change.old.generation, case .expression(let now, let isStored)? = column.generation, was == now else { return column }
        var expression = renaming(changes.columnNames, in: now)
        if change.old.type != column.type, let inner = Self.unwrapped(expression, from: change.old.type) { expression = inner }
        column.generation = .expression(expression, isStored: isStored)
        return column
    }

    /// The permissions, each after the one that lets its grantor give it.
    private func permissions(on columns: Set<String>) -> [TableDescription.Detail] {
        var waiting = details(SQLServerDriver.Details.permission).filter { columns.contains(changes.columnNames[$0.part] ?? $0.part) }
        var sorted: [TableDescription.Detail] = []
        while !waiting.isEmpty {
            let free = waiting.firstIndex { one in
                !waiting.contains {
                    $0 != one && $0.part == one.part && $0.values["state_desc"] == "GRANT_WITH_GRANT_OPTION"
                        && $0.values["permission_name"] == one.values["permission_name"] && $0.values["grantee"] == one.values["grantor"]
                }
            }
            sorted.append(waiting.remove(at: free ?? 0))
        }
        return sorted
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
        statements += statistics.map { "DROP STATISTICS \(table).\(Self.quoted($0.old.part))" }
        // Backwards: the clustered one is the first, and an XML index rests on the one before it.
        let gone = Set((changes.indexes.dropped + droppedIndexes + indexes.map(\.old)).map(\.name))
        statements += (draft.original?.indexes ?? []).reversed().filter { $0.constraint == nil && gone.contains($0.name) }.map {
            "DROP INDEX \(Self.quoted($0.name)) ON \(table)"
        }
        statements += dropping(constraints: (changes.uniqueConstraints.dropped + uniqueConstraints.map(\.old)).map(\.name))
        statements += dropping(constraints: (changes.primaryKey.dropped + primaryKey.map(\.old)).map(\.name))
        statements += dropping(constraints: try defaultsToDrop())
        statements += (bound(to: Set(changes.columns.dropped.map(\.name)).union(changes.columns.changed.filter { retyped.contains($0.new.name) }.map(\.old.name)))
            + replacedDefaults.filter { !retyped.contains(changes.columnNames[$0.part] ?? $0.part) })
            .map { "EXEC sys.sp_unbind\($0.values["what"] == "rule" ? "rule" : "efault") \(Self.text(table + "." + Self.quoted($0.part)))" }
        let columns = changes.columns.dropped + changes.columns.changed.filter { recomputed.contains($0.new.name) }.map(\.old)
        // A column computed from another goes first.
        statements += (columns.filter { $0.generation?.isComputed == true } + columns.filter { $0.generation?.isComputed != true }).map {
            "ALTER TABLE \(table) DROP COLUMN \(Self.quoted($0.name))"
        }
        return statements
    }

    private func bound(to columns: Set<String>) -> [TableDescription.Detail] { details(SQLServerDriver.Details.bound).filter { columns.contains($0.part) } }

    /// Bound defaults of columns that get one of their own: there is room for one.
    private var replacedDefaults: [TableDescription.Detail] {
        bound(to: Set(changes.columns.changed.filter { $0.old.defaultValue == nil && $0.new.defaultValue != nil }.map(\.old.name))).filter { $0.values["what"] == "default" }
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
            try TableChanges.renames(pairs, ignoringCase: !mindsCase).map { step in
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
            + pairs(changes.checks, but: checks.map(\.old.name) + droppedChecks.map(\.name)) + pairs(changes.foreignKeys, but: foreignKeys.map(\.old.name))
            + pairs(changes.triggers, but: changes.triggers.changed.filter(isRemade).map(\.old.name))
        let columns = changes.columns.changed.filter { recomputed.contains($0.new.name) }.map(\.old.name)
        return try rename(pairs(changes.columns, but: columns), "COLUMN") { table + "." + Self.quoted($0) }
            + rename(own, "OBJECT") { SQLServerConnection.qualified(draft.table.schema, $0) }
            + rename(pairs(changes.indexes, but: indexes.map(\.old.name) + droppedIndexes.map(\.name)), "INDEX") { table + "." + Self.quoted($0) }
    }

    // MARK: Columns

    private func check(_ column: Column) throws {
        if column.generation == .autoIncrement { throw Self.refusal("SQL Server has no AUTO_INCREMENT: make \(column.name) an identity column.") }
        if column.onUpdate != nil { throw Self.refusal("SQL Server has no ON UPDATE for a column: \(column.name) needs a trigger.") }
    }

    /// `old` is what a computed column was: without another type than that, its type follows from the expression.
    private func definition(_ column: Column, _ old: Column? = nil) throws -> String {
        try check(column)
        let name = Self.quoted(column.name)
        if case .expression(let expression, let isStored)? = column.generation {
            var value = expression
            if old?.type != column.type { value = "CONVERT(\(column.type), (\(expression)))" }
            if let collation = column.collation, old?.collation != collation { value = "(\(value)) COLLATE \(collation)" }
            return "\(name) AS (\(value))" + (isStored ? " PERSISTED" + (column.isNullable ? "" : " NOT NULL") : "")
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
        try changes.columns.changed.flatMap { change -> [String] in
            let (old, new) = (change.old, change.new)
            let name = Self.quoted(new.name)
            if case .expression(_, let was)? = old.generation, case .expression(_, let now)? = new.generation {
                guard was != now, !recomputed.contains(new.name) else { return [] }
                return ["ALTER TABLE \(table) ALTER COLUMN \(name) \(now ? "ADD" : "DROP") PERSISTED"]
            }
            guard altered.contains(new.name) else { return [] }
            var isRowID = false
            var words = [name, new.type]
            if let collation = new.collation { words.append("COLLATE \(collation)") }
            // Left out, the server takes away a mask and SPARSE, and says nothing.
            if let attributes = new.attributes {
                guard !["COLUMN_SET", "ENCRYPTED WITH", "GENERATED ALWAYS"].contains(where: attributes.contains) else {
                    throw Self.refusal("The type of \(old.name) cannot be changed here, as it is \(attributes).")
                }
                // It has to be off meanwhile.
                isRowID = attributes.hasSuffix("ROWGUIDCOL")
                let kept = isRowID ? String(attributes.dropLast("ROWGUIDCOL".count)).trimmingCharacters(in: .whitespaces) : attributes
                if !kept.isEmpty { words.append(kept) }
            }
            let change = "ALTER TABLE \(table) ALTER COLUMN \(words.joined(separator: " ")) \(new.isNullable ? "NULL" : "NOT NULL")"
            guard isRowID else { return [change] }
            func turn(_ word: String) -> String { "ALTER TABLE \(table) ALTER COLUMN \(name) \(word) ROWGUIDCOL" }
            return [turn("DROP"), change] + (new.type == "uniqueidentifier" ? [turn("ADD")] : [])
        }
    }

    private func additions() throws -> [String] {
        let columns = try changes.columns.added.map { try definition($0) }
            + changes.columns.changed.filter { recomputed.contains($0.new.name) }.map { try definition(remade($0), $0.old) }
        var statements: [String] = []
        if !columns.isEmpty {
            statements.append("ALTER TABLE \(table) ADD" + (columns.count == 1 ? " " : "\n    ") + columns.joined(separator: ",\n    "))
        }
        let names = changes.columnNames
        for permission in permissions(on: recomputed) {
            let name = names[permission.part] ?? permission.part
            let (values, state) = (permission.values, permission.values["state_desc"] ?? "")
            let isPassedOn = state == "GRANT_WITH_GRANT_OPTION"
            statements.append(
                "\(isPassedOn ? "GRANT" : state) \(values["permission_name"] ?? "") ON \(table) (\(Self.quoted(name))) TO \(Self.quoted(values["grantee"] ?? ""))"
                    + (isPassedOn ? " WITH GRANT OPTION" : "") + (values["grantor"] == "dbo" ? "" : " AS \(Self.quoted(values["grantor"] ?? ""))"))
        }
        let replaced = replacedDefaults
        for part in bound(to: Set(changes.columns.changed.filter { retyped.contains($0.new.name) }.map(\.old.name))) where !replaced.contains(part) {
            let column = table + "." + Self.quoted(names[part.part] ?? part.part)
            statements.append("EXEC sys.sp_bind\(part.values["what"] == "rule" ? "rule" : "efault") \(Self.text(part.values["name"] ?? "")), \(Self.text(column))")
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
        for new in statistics.compactMap(\.new) {
            let options = [new.values["no_recompute"] == "1" ? "NORECOMPUTE" : nil, new.values["is_incremental"] == "1" ? "INCREMENTAL = ON" : nil].compactMap { $0 }
            statements.append(
                "CREATE STATISTICS \(Self.quoted(new.part)) ON \(table) \(Self.list(new.columns))" + (new.values["filter_definition"].map { " WHERE \($0)" } ?? "")
                    + (options.isEmpty ? "" : " WITH " + options.joined(separator: ", ")))
        }
        for (new, old) in checks.map({ ($0.new, Optional($0.old)) }) + changes.checks.added.map({ ($0, nil) }) {
            add(check(new, old), isEnforced: new.isEnforced && !(old.map { unchecked.contains($0.name) } ?? false))
            if !new.isEnforced { statements.append(try switchedOff(new.name)) }
        }
        for (new, old) in foreignKeys.map({ ($0.new, Optional($0.old)) }) + changes.foreignKeys.added.map({ ($0, nil) }) {
            add(foreignKey(new, old), isEnforced: new.isEnforced && !(old.map { unchecked.contains($0.name) } ?? false))
            if !new.isEnforced { statements.append(try switchedOff(new.name)) }
        }
        // Last: a foreign key cannot be made to one that is off.
        statements += uniqueConstraints.filter { changes.index(enforcing: $0.old)?.isInUse == false }.map { disabled($0.new.name) }
        return statements + (indexes.map(\.new) + changes.indexes.added).filter { !$0.isInUse }.map { disabled($0.name) }
    }

    private func disabled(_ index: String) -> String { "ALTER INDEX \(Self.quoted(index)) ON \(table) DISABLE" }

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
            return Self.named(new.name) + kind + (isTaken ? " NONCLUSTERED (" : " (") + new.columns.map(columnName).joined(separator: ", ") + ")"
        }
        let columns = new.columns.map { column in
            columnName(column) + (index.parts.contains { [.column(column), .expression(column)].contains($0.term) && $0.isDescending } ? " DESC" : "")
        }
        return Self.named(new.name) + "\(kind) \(index.method.uppercased()) (\(columns.joined(separator: ", ")))" + (index.attributes.map { " " + placed($0) } ?? "")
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
        return try (all.filter { isClustered($0.0) } + all.filter { !isClustered($0.0) }).map { try index($0, $1) }
    }

    private func index(_ new: TableDescription.Index, _ old: TableDescription.Index?) throws -> String {
        guard !new.name.isEmpty else { throw Self.refusal("SQL Server needs a name for every index.") }
        guard !new.parts.contains(where: { $0.prefixLength != nil }) else { throw Self.refusal("SQL Server has no index on the start of a column.") }
        let isColumnstore = new.method == "nonclustered columnstore"
        var columns = try new.parts.map { part in
            let order = part.isDescending && !isColumnstore ? " DESC" : ""
            switch part.term {
            case .column(let name): return Self.quoted(name) + order
            case .expression(let name) where SQLServerDriver.graphColumns.contains(name): return name + order
            case .expression: throw Self.refusal("SQL Server has no index on an expression: add a computed column, and index that.")
            }
        }
        // An XML index and its like are only made again as they were.
        let isPlain = ["clustered", "nonclustered"].contains(new.method)
        let isOrdered = old?.definition?.contains(" ORDER (") == true
        guard isPlain || (isColumnstore && !isOrdered) else {
            var same = new
            same.comment = old?.comment
            guard let old, old == same, let definition = old.definition, !Self.quotedNames(in: definition).contains(where: { changes.columnNames[$0] != nil }) else {
                throw Self.refusal("The \(new.method) index \(new.name) cannot be changed or made again here: drop it first, and make it again in a query.")
            }
            return definition
        }
        if isColumnstore, new.isUnique { throw Self.refusal("A columnstore index cannot be unique: \(new.name).") }
        if columns.isEmpty { throw Self.refusal("The index \(new.name) needs a column.") }
        // The clustered one is the table itself, and a columnstore one only has columns.
        if new.method == "clustered", new.predicate != nil { throw Self.refusal("A clustered index cannot have a condition: \(new.name).") }
        if isColumnstore { columns += new.includedColumns.map(columnName) }
        var sql = "CREATE \(new.isUnique ? "UNIQUE " : "")\(new.method.uppercased()) INDEX \(Self.quoted(new.name)) ON \(table) (\(columns.joined(separator: ", ")))"
        if !new.includedColumns.isEmpty, new.method == "nonclustered" { sql += " INCLUDE (\(new.includedColumns.map(columnName).joined(separator: ", ")))" }
        if let predicate = new.predicate { sql += " WHERE \(predicate)" }
        // Those of another kind of index may not suit this one.
        let isAlike = old.map { $0.method == new.method || ["clustered", "nonclustered"].contains($0.method) && isPlain } ?? true
        if isAlike, var attributes = new.attributes.map(placed) {
            if !new.isUnique {
                for option in ["IGNORE_DUP_KEY = ON, ", ", IGNORE_DUP_KEY = ON", "WITH (IGNORE_DUP_KEY = ON)"] {
                    attributes = attributes.replacingOccurrences(of: option, with: "")
                }
            }
            if !attributes.isEmpty { sql += " " + attributes.trimmingCharacters(in: .whitespaces) }
        }
        return sql
    }

    private static func quotedNames(in sql: String) -> [String] {
        SQLTokenizer.tokens(in: sql, dialect: .sqlServer).filter { $0.kind == .quotedIdentifier }
            .map { SQLDialect.sqlServer.plainName((sql as NSString).substring(with: $0.range), isQuoted: true) }
    }

    // MARK: Triggers and comments

    /// The last semicolon stays, as a `MERGE` needs its own.
    private func triggers() -> [String] {
        let made = changes.triggers.changed.filter(isRemade).map(\.new) + changes.triggers.added
        let switched = changes.triggers.changed.filter { !isRemade($0) && $0.old.isEnabled != $0.new.isEnabled }.map(\.new)
        return made.flatMap { trigger in
            trigger.settings.map(\.before) + [trigger.definition.trimmingCharacters(in: .whitespacesAndNewlines)]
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
        func restore(_ level: String, _ old: String, _ new: String) throws {
            for property in details(SQLServerDriver.Details.property) where property.part == old && property.values["level"] == level {
                guard let schema = draft.table.schema else { throw Self.refusal("A property needs the schema of its table.") }
                let (type, value) = (property.values["type"] ?? "nvarchar", property.values["value"])
                let isText = ["char", "varchar", "nchar", "nvarchar"].contains(type)
                let size = ["decimal", "numeric"].contains(type) ? "(\(property.values["precision"] ?? "38"),\(property.values["scale"] ?? "0"))" : type.hasSuffix("binary") ? "(8000)" : ""
                let style = type.hasSuffix("binary") ? ", 1" : ""
                let written = value.map { !isText ? "@value" : type.hasPrefix("n") ? Self.text($0) : SQLServerDriver.quoted($0) } ?? "NULL"
                let start = isText || value == nil ? "" : "DECLARE @value sql_variant = CONVERT(\(type)\(size), \(Self.text(value ?? ""))\(style))\n"
                statements.append(
                    start + "EXEC sys.sp_addextendedproperty \(Self.text(property.values["name"] ?? "")), \(written), 'SCHEMA', \(Self.text(schema)), "
                        + "'TABLE', \(Self.text(draft.table.name)), '\(level)', \(Self.text(new))")
            }
        }
        // They go along with a column.
        let lost = Set(droppedChecks.map(\.name) + droppedIndexes.map(\.name))
        /// One made again has lost the comment it had.
        func all<Part: TablePart>(
            _ kind: String, _ list: TableChanges.List<Part>, remade: [Change<Part>], _ comment: (Part) -> String?
        ) throws {
            let names = Set(remade.map(\.old.name))
            for change in remade {
                try say((kind, change.new.name), nil, comment(change.new))
                try restore(kind, change.old.name, change.new.name)
            }
            for change in list.changed where !names.contains(change.old.name) && !lost.contains(change.old.name) { try say((kind, change.new.name), comment(change.old), comment(change.new)) }
            for part in list.added { try say((kind, part.name), nil, comment(part)) }
        }
        try say(nil, draft.original?.comment, draft.comment)
        try all("COLUMN", changes.columns, remade: changes.columns.changed.filter { recomputed.contains($0.new.name) }, \.comment)
        try all("CONSTRAINT", changes.primaryKey, remade: primaryKey, \.comment)
        try all("CONSTRAINT", changes.uniqueConstraints, remade: uniqueConstraints, \.comment)
        // The index of a key made again is new too.
        for change in primaryKey + uniqueConstraints {
            try say(("INDEX", change.new.name), nil, changes.index(enforcing: change.old)?.comment)
            try restore("INDEX", change.old.name, change.new.name)
        }
        for change in changes.columns.changed where isDefaultRemade(change) && change.new.defaultValue != nil {
            if let name = change.old.defaultName { try restore("CONSTRAINT", name, name) }
        }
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
