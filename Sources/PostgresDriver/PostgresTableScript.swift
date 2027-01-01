import DatabaseDriver
import Foundation

extension PostgresDriver {
    public func script(for draft: TableDraft) throws -> TableScript {
        TableScript(statements: try PostgresTableWriter(draft).statements(), isAtomic: true)
    }

    /// The server cuts a longer name short, and only gives a notice of it.
    public func statement(renaming object: CatalogObject, to name: String) throws -> String {
        try checkLength(of: name)
        return dialect.statement(renaming: object, to: name)
    }

    public func statement(creatingDatabase name: String, options: [String: String]) throws -> String {
        try checkLength(of: name)
        var words = ["CREATE DATABASE \(dialect.identifier(name))"]
        if let owner = options["owner"] { words.append("OWNER \(dialect.identifier(owner))") }
        // Any other template may hold text in its own encoding and order, and
        // the server lets a copy of it have no other.
        let isOther = options["encoding"] != nil || options["locale"] != nil
        if let template = options["template"] ?? (isOther ? "template0" : nil) {
            words.append("TEMPLATE \(dialect.identifier(template))")
        }
        if let encoding = options["encoding"] { words.append("ENCODING \(PostgresConnection.commentLiteral(encoding))") }
        // Not LOCALE, which servers before 13 do not have.
        if let locale = options["locale"].map(PostgresConnection.commentLiteral) {
            words.append("LC_COLLATE \(locale) LC_CTYPE \(locale)")
        }
        return words.joined(separator: " ")
    }

    /// The server cuts a longer name short, and says so only in a notice.
    private func checkLength(of name: String) throws {
        guard name.utf8.count <= 63 else {
            throw DatabaseError(kind: .query, message: "A PostgreSQL name can be at most 63 bytes long.")
        }
    }
}

/// Writes what a draft changes as PostgreSQL's statements. What a constraint
/// or an index has that `TableDescription` does not say (`DEFERRABLE`, an
/// operator class) is taken from its definition when it is made anew.
private struct PostgresTableWriter {
    private let draft: TableDraft
    private let changes: TableChanges
    private let table: String

    init(_ draft: TableDraft) throws {
        guard draft.table.kind == .table else {
            throw DatabaseError(kind: .query, message: "A \(draft.table.kind.rawValue) cannot be designed as a table.")
        }
        self.draft = draft
        changes = try TableChanges(draft)
        table = Self.qualified(draft.table.schema, draft.table.name)
    }

    private static func quoted(_ name: String) -> String { SQLDialect.postgres.identifier(name) }
    private static func qualified(_ schema: String?, _ name: String) -> String {
        (schema.map { quoted($0) + "." } ?? "") + quoted(name)
    }
    private static func list(_ names: [String]) -> String { "(" + names.map(quoted).joined(separator: ", ") + ")" }

    private static func refusal(_ message: String) -> DatabaseError { DatabaseError(kind: .query, message: message) }

    func statements() throws -> [String] {
        let constraints = try constraintsToAdd()
        var statements: [String] = []
        if draft.original == nil {
            let lines = try changes.columns.added.map(column) + constraints
            var create = "CREATE TABLE \(table) (" + (lines.isEmpty ? ")" : "\n    " + lines.joined(separator: ",\n    ") + "\n)")
            for option in changes.options { create += "\n" + (try self.option(option)) }
            statements.append(create)
            statements += try indexesToAdd()
        } else {
            statements += drops()
            statements += renames()
            // A new column may be computed from one with a new type, and an
            // old one may now be computed from a new one.
            let (retyping, settling) = try columnChanges()
            statements += retyping
            statements += alter(try changes.columns.added.map { "ADD COLUMN " + (try column($0)) })
            statements += settling
            // Indexes first: a foreign key to the table itself may rest on one.
            statements += try indexesToAdd()
            statements += alter(constraints.map { "ADD " + $0 })
            statements += try changes.options.map { "ALTER TABLE \(table) SET " + (try option($0)) }
        }
        statements += triggers()
        statements += try comments()
        return statements
    }

    /// One statement for all of them, so the table is gone through once.
    private func alter(_ actions: [String]) -> [String] {
        guard !actions.isEmpty else { return [] }
        return ["ALTER TABLE \(table)" + (actions.count == 1 ? " " : "\n    ") + actions.joined(separator: ",\n    ")]
    }

    private func option(_ option: TableDescription.Option) throws -> String {
        guard option.id == "tablespace" else { throw Self.refusal("PostgreSQL tables have no \(option.label.lowercased()).") }
        return "TABLESPACE \(Self.quoted(option.value))"
    }

    // MARK: Taking away and renaming

    private func isRemade(_ change: TableChanges.Change<TableDescription.Key>) -> Bool {
        change.differs { $0.comment = nil }
    }
    private func isRemade(_ change: TableChanges.Change<TableDescription.Check>) -> Bool {
        change.differs { $0.comment = nil }
    }
    private func isRemade(_ change: TableChanges.Change<TableDescription.ForeignKey>) -> Bool {
        change.differs { $0.comment = nil }
    }
    private func isRemade(_ change: TableChanges.Change<TableDescription.Index>) -> Bool {
        change.differs { $0.comment = nil }
    }
    private func isRemade(_ change: TableChanges.Change<TableDescription.Trigger>) -> Bool {
        change.differs {
            $0.comment = nil
            $0.isEnabled = true
            $0.functionDefinition = nil
        }
    }

    /// What rests on something goes before it.
    private func drops() -> [String] {
        var statements = (changes.triggers.dropped + changes.triggers.changed.filter(isRemade).map(\.old))
            .map { "DROP TRIGGER \(Self.quoted($0.name)) ON \(table)" }
        var constraints = (changes.foreignKeys.dropped + changes.foreignKeys.changed.filter(isRemade).map(\.old)).map(\.name)
        constraints += (changes.checks.dropped + changes.checks.changed.filter(isRemade).map(\.old)).map(\.name)
        constraints += (changes.uniqueConstraints.dropped + changes.uniqueConstraints.changed.filter(isRemade).map(\.old))
            .map(\.name)
        constraints += (changes.primaryKey.dropped + changes.primaryKey.changed.filter(isRemade).map(\.old)).map(\.name)
        constraints += changes.indexes.dropped.compactMap(\.constraint)
        statements += alter(constraints.map { "DROP CONSTRAINT \(Self.quoted($0))" })
        statements += (changes.indexes.dropped.filter { $0.constraint == nil }
            + changes.indexes.changed.filter(isRemade).map(\.old))
            .map { "DROP INDEX \(Self.qualified(draft.table.schema, $0.name))" }
        // A column computed from another goes first.
        let columns = changes.columns.dropped
        statements += alter(
            (columns.filter(\.isComputed) + columns.filter { !$0.isComputed })
                .map { "DROP COLUMN \(Self.quoted($0.name))" })
        return statements
    }

    private func renames() -> [String] {
        func steps<Part>(
            _ list: TableChanges.List<Part>, _ isRemade: (TableChanges.Change<Part>) -> Bool = { _ in false }
        ) -> [(old: String, new: String)] {
            TableChanges.renames(list.changed.filter { $0.isRenamed && !isRemade($0) }.map { ($0.old.name, $0.new.name) })
        }
        func rename(_ kind: String) -> ((old: String, new: String)) -> String {
            { "ALTER TABLE \(table) RENAME \(kind) \(Self.quoted($0.old)) TO \(Self.quoted($0.new))" }
        }
        return steps(changes.columns).map(rename("COLUMN"))
            + (steps(changes.primaryKey, isRemade) + steps(changes.uniqueConstraints, isRemade)
                + steps(changes.checks, isRemade) + steps(changes.foreignKeys, isRemade)).map(rename("CONSTRAINT"))
            + steps(changes.indexes, isRemade).map {
                "ALTER INDEX \(Self.qualified(draft.table.schema, $0.old)) RENAME TO \(Self.quoted($0.new))"
            }
            + steps(changes.triggers, isRemade).map {
                "ALTER TRIGGER \(Self.quoted($0.old)) ON \(table) RENAME TO \(Self.quoted($0.new))"
            }
    }

    // MARK: Columns

    private func check(_ column: TableDescription.Column) throws {
        if column.generation == .autoIncrement {
            throw Self.refusal("PostgreSQL has no AUTO_INCREMENT: make \(column.name) an identity column.")
        }
        if column.onUpdate != nil {
            throw Self.refusal("PostgreSQL has no ON UPDATE for a column: \(column.name) needs a trigger.")
        }
    }

    private func column(_ column: TableDescription.Column) throws -> String {
        try check(column)
        var line = "\(Self.quoted(column.name)) \(column.type)"
        if let collation = column.collation { line += " COLLATE \(collation)" }
        switch column.generation {
        case .expression(let expression, let isStored)?:
            line += " GENERATED ALWAYS AS (\(expression)) \(isStored ? "STORED" : "VIRTUAL")"
        case .identity(let always)?: line += " GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY"
        case .autoIncrement?, nil:
            if let value = column.defaultValue { line += " DEFAULT \(value)" }
        }
        return line + (column.isNullable ? "" : " NOT NULL")
    }

    /// In three passes: what stands in the way of a new type goes and the
    /// types change, which is `retyping`; then the rest is set.
    private func columnChanges() throws -> (retyping: [String], settling: [String]) {
        var before: [String] = []
        var types: [String] = []
        var after: [String] = []
        var counters: [String] = []
        for change in changes.columns.changed {
            let (old, new) = (change.old, change.new)
            try check(new)
            let name = Self.quoted(new.name)
            let isRetyped = old.type != new.type || old.collation != new.collation
            let conversion = new.isComputed ? nil : Self.conversion(of: name, from: old.type, to: new.type)

            let hadDefault = old.generation == nil && old.defaultValue != nil
            let newDefault = new.generation == nil ? new.defaultValue : nil
            // The server converts a default as it does the rows, but only where it needs no telling how.
            let dropsDefault = hadDefault && (newDefault == nil || (isRetyped && conversion != nil))
            if dropsDefault { before.append("ALTER COLUMN \(name) DROP DEFAULT") }

            switch (old.generation, new.generation) {
            case (let was, let now) where was == now: break
            case (.identity?, .identity(let always)?):
                after.append("ALTER COLUMN \(name) SET GENERATED \(always ? "ALWAYS" : "BY DEFAULT")")
            case (.expression(_, let wasStored)?, .expression(let expression, let isStored)?) where wasStored == isStored:
                after.append("ALTER COLUMN \(name) SET EXPRESSION AS (\(expression))")
            case (_, .expression?):
                throw Self.refusal(
                    "PostgreSQL cannot turn the column \(old.name) into this kind of generated column: drop it and add a new one.")
            case (let was, let now):
                if case .identity? = was { before.append("ALTER COLUMN \(name) DROP IDENTITY") }
                if case .expression? = was { before.append("ALTER COLUMN \(name) DROP EXPRESSION") }
                if case .identity(let always)? = now {
                    after.append("ALTER COLUMN \(name) ADD GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY")
                    // It would count from 1, into the rows there are.
                    counters.append(
                        "SELECT pg_catalog.setval(pg_catalog.pg_get_serial_sequence(\(PostgresConnection.commentLiteral(table)), "
                            + "\(PostgresConnection.commentLiteral(new.name))), max(\(name))) FROM \(table) HAVING max(\(name)) > 0")
                }
            }

            if isRetyped {
                types.append(
                    "ALTER COLUMN \(name) TYPE \(new.type)" + (new.collation.map { " COLLATE \($0)" } ?? "")
                        + (conversion.map { " USING \($0)" } ?? ""))
            }
            if old.isNullable != new.isNullable {
                // Before the identity, which wants it so.
                after.insert("ALTER COLUMN \(name) \(new.isNullable ? "DROP" : "SET") NOT NULL", at: 0)
            }
            if let newDefault, dropsDefault || !hadDefault || newDefault != old.defaultValue {
                after.append("ALTER COLUMN \(name) SET DEFAULT \(newDefault)")
            }
        }
        return (alter(before) + alter(types), alter(after) + counters)
    }

    /// What `USING` must say for the rows to be converted, or nil where the
    /// server does it by itself. Only where it must: a cast that is written
    /// out cuts a text too long for its new type, which is otherwise an error.
    static func conversion(of column: String, from old: String, to new: String) -> String? {
        let (from, to) = (TypeFamily(old), TypeFamily(new))
        if to.kind == .text && !to.isArray { return nil }
        if from == to { return nil }
        // What has no cast of its own goes by way of its text.
        let isDirect =
            from.isArray == to.isArray && (from.kind == .text || (from.kind == .number && to.kind == .boolean)
                || (from.kind == .boolean && to.kind == .number))
        return isDirect ? "\(column)::\(new)" : "\(column)::text::\(new)"
    }

    /// Types that turn into each other without being told how.
    private struct TypeFamily: Equatable {
        enum Kind: Equatable {
            case text, number, boolean, time, json, network, bits
            case other(String)
        }
        var kind: Kind
        var isArray: Bool

        init(_ type: String) {
            let name = type.lowercased()
            isArray = name.hasSuffix("]")
            // The words before any `(10,2)` or `[]`.
            let base = name.prefix { $0 != "(" && $0 != "[" }.trimmingCharacters(in: .whitespaces)
            kind =
                switch base {
                case "text", "character varying", "varchar", "character", "char", "bpchar", "name": .text
                case "smallint", "integer", "bigint", "int", "int2", "int4", "int8", "numeric", "decimal", "real",
                    "double precision", "float", "float4", "float8":
                    .number
                case "boolean", "bool": .boolean
                case "date", "timestamp", "timestamp without time zone", "timestamp with time zone", "timestamptz": .time
                case "json", "jsonb": .json
                case "inet", "cidr": .network
                case "bit", "bit varying", "varbit": .bits
                // By its whole name, where case may matter.
                default: .other(type.prefix { $0 != "(" && $0 != "[" }.trimmingCharacters(in: .whitespaces))
                }
        }
    }

    // MARK: Constraints

    private func constraintsToAdd() throws -> [String] {
        func named(_ name: String, _ definition: String) -> String {
            // Without a name the server gives one.
            (name.isEmpty ? "" : "CONSTRAINT \(Self.quoted(name)) ") + definition
        }
        func all<Part>(
            _ list: TableChanges.List<Part>, _ isRemade: (TableChanges.Change<Part>) -> Bool,
            _ definition: (_ new: Part, _ old: Part?) -> String
        ) -> [String] {
            list.changed.filter(isRemade).map { named($0.new.name, definition($0.new, $0.old)) }
                + list.added.map { named($0.name, definition($0, nil)) }
        }
        return all(changes.primaryKey, isRemade) { key("PRIMARY KEY", $0, $1) }
            + all(changes.uniqueConstraints, isRemade) { key("UNIQUE", $0, $1) }
            + all(changes.checks, isRemade, check)
            + all(changes.foreignKeys, isRemade, foreignKey)
    }

    private func key(_ kind: String, _ new: TableDescription.Key, _ old: TableDescription.Key?) -> String {
        guard var words = old?.definition.map(Words.init)?.all, let place = words.firstIndex(where: \.isList) else {
            return "\(kind) \(Self.list(new.columns))"
        }
        let isPeriod = words[place].text.hasSuffix(" WITHOUT OVERLAPS)")
        words[place].text = isPeriod ? Self.list(new.columns).dropLast() + " WITHOUT OVERLAPS)" : Self.list(new.columns)
        if let included = words.indices.dropFirst(place + 1).first(where: { words[$0].isList && words[$0 - 1].text == "INCLUDE" }) {
            words[included].text = renamed(words[included].text)
        }
        return words.map(\.text).joined(separator: " ")
    }

    private func check(_ new: TableDescription.Check, _ old: TableDescription.Check?) -> String {
        let had = old?.definition.map(Words.init)?.all.drop { !$0.isList }.dropFirst().map(\.text).joined(separator: " ") ?? ""
        var definition = "CHECK (\(new.expression))"
        if had.contains("NO INHERIT") { definition += " NO INHERIT" }
        if !new.isEnforced {
            definition += " NOT ENFORCED"
        } else if had.contains("NOT VALID") {
            definition += " NOT VALID"
        }
        return definition
    }

    private func foreignKey(_ new: TableDescription.ForeignKey, _ old: TableDescription.ForeignKey?) -> String {
        let words = old?.definition.map(Words.init)?.all ?? []
        let lists = words.indices.filter { words[$0].isList }
        // `PERIOD` stands before the last column of each side.
        let isPeriod = lists.first.map { words[$0].text.contains("PERIOD ") } ?? false
        func columns(_ names: [String]) -> String {
            guard isPeriod, let last = names.last else { return Self.list(names) }
            return "(" + (names.dropLast().map(Self.quoted) + ["PERIOD " + Self.quoted(last)]).joined(separator: ", ") + ")"
        }
        var definition = "FOREIGN KEY \(columns(new.columns)) REFERENCES "
            + Self.qualified(new.referencedSchema, new.referencedTable) + columns(new.referencedColumns)
        let tail = lists.count > 1 ? Array(words[(lists[1] + 1)...]) : []
        if tail.first?.text == "MATCH" { definition += " MATCH FULL" }
        if new.onUpdate != "NO ACTION" { definition += " ON UPDATE \(new.onUpdate)" }
        if new.onDelete != "NO ACTION" {
            definition += " ON DELETE \(new.onDelete)"
            // `SET NULL (a)` sets only some of the columns.
            if new.onDelete == old?.onDelete, let some = tail.first(where: \.isList) { definition += " " + renamed(some.text) }
        }
        let state = tail.drop { !["DEFERRABLE", "INITIALLY", "NOT"].contains($0.text) }
        return ([definition] + state.map(\.text)).joined(separator: " ")
    }

    /// A list of columns from a definition, by their new names.
    private func renamed(_ list: String) -> String {
        Self.list(Words.items(list).map { item in
            let name = Words.leadingName(item).name
            return changes.columnNames[name] ?? name
        })
    }

    // MARK: Indexes

    private func indexesToAdd() throws -> [String] {
        let remade = changes.indexes.changed.filter(isRemade)
        for change in changes.indexes.changed where change.old.constraint != nil {
            throw Self.refusal("The constraint \(change.old.name) cannot be changed here: drop it and add it again.")
        }
        return try remade.map { try index($0.new, $0.old) } + changes.indexes.added.map { try index($0, nil) }
    }

    private func index(_ new: TableDescription.Index, _ old: TableDescription.Index?) throws -> String {
        guard !new.parts.contains(where: { $0.prefixLength != nil }) else {
            throw Self.refusal("PostgreSQL has no index on the start of a column: index an expression instead.")
        }
        // Another method has other operator classes and settings.
        let old = old?.method == new.method ? old : nil
        let words = old?.definition.map(Words.init)?.all ?? []
        let list = words.firstIndex(where: \.isList)
        let texts = list.map { Words.items(words[$0].text) } ?? []

        let parts = new.parts.map { part in
            let quotedTerm =
                switch part.term {
                case .column(let column): Self.quoted(column)
                case .expression(let expression): "(\(expression))"
                }
            let place = old?.parts.firstIndex { $0.term == part.term }
            guard let old, let place, texts.indices.contains(place) else {
                return quotedTerm + (part.isDescending ? " DESC" : "")
            }
            var text = texts[place]
            if case .column = part.term { text = quotedTerm + Words.leadingName(text).rest }
            guard old.parts[place].isDescending != part.isDescending else { return text }
            for direction in [" NULLS FIRST", " NULLS LAST", " DESC"] where text.hasSuffix(direction) {
                text.removeLast(direction.count)
            }
            return text + (part.isDescending ? " DESC" : "")
        }

        var sql = "CREATE \(new.isUnique ? "UNIQUE " : "")INDEX " + (new.name.isEmpty ? "" : Self.quoted(new.name) + " ")
            + "ON \(table)" + (new.method.isEmpty ? "" : " USING \(new.method)") + " (\(parts.joined(separator: ", ")))"
        if !new.includedColumns.isEmpty { sql += " INCLUDE \(Self.list(new.includedColumns))" }
        if let list {
            var rest = words[(list + 1)...].prefix { $0.text != "WHERE" }
            if rest.first?.text == "INCLUDE" { rest = rest.dropFirst(2) }
            if !new.isUnique, rest.first?.text == "NULLS" {
                rest = rest.drop { ["NULLS", "NOT", "DISTINCT"].contains($0.text) }
            }
            if !rest.isEmpty { sql += " " + rest.map(\.text).joined(separator: " ") }
        }
        if let predicate = new.predicate { sql += " WHERE \(predicate)" }
        return sql
    }

    // MARK: Triggers and comments

    /// A function whose statement is new or was edited is made first, once:
    /// the trigger that runs it may be made right after.
    private func triggers() -> [String] {
        let made = changes.triggers.changed.filter(isRemade).map(\.new) + changes.triggers.added
        let switched = changes.triggers.changed.filter { !isRemade($0) && $0.old.isEnabled != $0.new.isEnabled }.map(\.new)
        var functions: [String] = []
        let edited = changes.triggers.changed.filter { $0.old.functionDefinition != $0.new.functionDefinition }.map(\.new)
        for function in (edited + changes.triggers.added).compactMap({ $0.functionDefinition?.withoutSemicolon })
        where !function.isEmpty && !functions.contains(function) {
            functions.append(function)
        }
        return functions + made.map { $0.definition.withoutSemicolon }
            + (made.filter { !$0.isEnabled } + switched).map {
                "ALTER TABLE \(table) \($0.isEnabled ? "ENABLE" : "DISABLE") TRIGGER \(Self.quoted($0.name))"
            }
    }

    private func comments() throws -> [String] {
        var statements: [String] = []
        func say(_ what: String, _ comment: String?) {
            statements.append("COMMENT ON \(what) IS \(comment.map(PostgresConnection.commentLiteral) ?? "NULL")")
        }
        /// One made anew has lost the comment it had.
        func all<Part>(
            _ list: TableChanges.List<Part>, _ comment: (Part) -> String?,
            _ isRemade: (TableChanges.Change<Part>) -> Bool, _ what: (String) -> String
        ) throws {
            for change in list.changed {
                let had = isRemade(change) ? nil : comment(change.old)
                if had != comment(change.new) { say(what(change.new.name), comment(change.new)) }
            }
            for part in list.added where comment(part) != nil {
                guard !part.name.isEmpty else { throw Self.refusal("What has a comment needs a name.") }
                say(what(part.name), comment(part))
            }
        }
        if changes.isCommentChanged { say("TABLE \(table)", draft.comment) }
        try all(changes.columns, \.comment, { _ in false }) { "COLUMN \(table).\(Self.quoted($0))" }
        func constraint(_ name: String) -> String { "CONSTRAINT \(Self.quoted(name)) ON \(table)" }
        try all(changes.primaryKey, \.comment, isRemade, constraint)
        try all(changes.uniqueConstraints, \.comment, isRemade, constraint)
        // The index of a key made anew is new too.
        for change in (changes.primaryKey.changed + changes.uniqueConstraints.changed).filter(isRemade) {
            guard let comment = changes.index(enforcing: change.old)?.comment else { continue }
            say("INDEX \(Self.qualified(draft.table.schema, change.new.name))", comment)
        }
        try all(changes.checks, \.comment, isRemade, constraint)
        try all(changes.foreignKeys, \.comment, isRemade, constraint)
        try all(changes.indexes, \.comment, isRemade) { "INDEX \(Self.qualified(draft.table.schema, $0))" }
        try all(changes.triggers, \.comment, isRemade) { "TRIGGER \(Self.quoted($0)) ON \(table)" }
        return statements
    }
}

extension TableDescription.Column {
    fileprivate var isComputed: Bool { if case .expression? = generation { true } else { false } }
}

extension String {
    fileprivate var withoutSemicolon: String {
        var text = trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
    }
}

/// A definition as the server writes it, in its words: each list in
/// parentheses is one, whatever is in it. Quotes are doubled inside quotes
/// there, never escaped otherwise, so each simply opens or closes.
private struct Words {
    struct Word {
        var text: String
        var isList: Bool { text.hasPrefix("(") }
    }

    var all: [Word]

    init(_ definition: String) {
        all = Self.split(definition, startsAtList: true) { $0 == " " }.map { Word(text: $0) }
    }

    /// What is in a list, between its commas.
    static func items(_ list: String) -> [String] {
        split(String(list.dropFirst().dropLast()), startsAtList: false) { $0 == "," }
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The name something starts with, not quoted, and what follows it.
    static func leadingName(_ text: String) -> (name: String, rest: String) {
        guard text.hasPrefix("\"") else {
            let name = text.prefix { $0 != " " }
            return (String(name), String(text[name.endIndex...]))
        }
        var isQuoted = false
        let end = text.indices.first { place in
            if text[place] == "\"" { isQuoted.toggle() }
            return !isQuoted && text[place] == " "
        } ?? text.endIndex
        let name = text[..<end].dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"")
        return (name, String(text[end...]))
    }

    private static func split(_ text: String, startsAtList: Bool, at isSeparator: (Character) -> Bool) -> [String] {
        var pieces: [String] = []
        var piece = ""
        var depth = 0
        var quote: Character?
        for character in text {
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "(" {
                if startsAtList, depth == 0, !piece.isEmpty {
                    pieces.append(piece)
                    piece = ""
                }
                depth += 1
            } else if character == ")" {
                depth -= 1
            } else if depth == 0, isSeparator(character) {
                if !piece.isEmpty { pieces.append(piece) }
                piece = ""
                continue
            }
            piece.append(character)
        }
        return piece.isEmpty ? pieces : pieces + [piece]
    }
}
