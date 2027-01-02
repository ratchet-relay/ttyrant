import DatabaseDriver
import Foundation

/// What a database's tables, views and routines are made of, from
/// `information_schema`, and the statements that make them, from
/// `SHOW CREATE`.
///
/// The rows of `information_schema` are read whole and by name: MySQL and
/// MariaDB, and versions of each, do not have all the same columns.
extension MySQLConnection {
    func describe(_ table: CatalogObject) async throws -> TableDescription {
        try await reading { try self.description(of: table) }
    }

    func columnChoices() async throws -> ColumnChoices {
        let sql = "SELECT DISTINCT COLLATION_NAME FROM information_schema.COLLATIONS ORDER BY COLLATION_NAME"
        let names = try await onQueue { try self.runBlocking(sql, rowLimit: .max).first?.rows.compactMap { $0[0] } ?? [] }
        let options = (try? await onQueue { try self.tableOptions() }) ?? []
        return ColumnChoices(collations: names.map { .init(name: $0, sql: $0) }, tableOptions: options)
    }

    /// A new database has two of the options a table has.
    func databaseChoices() async throws -> [String: [ColumnChoices.TableOption.Value]] {
        let options = try await onQueue { try self.tableOptions() }
        return Dictionary(uniqueKeysWithValues: options.filter { $0.id != "engine" }.map { ($0.id, $0.values) })
    }

    /// The engines a table can be stored in, the character sets and the
    /// collations. A character set brings its usual collation and a
    /// collation its character set: one of another set is refused.
    private func tableOptions() throws -> [ColumnChoices.TableOption] {
        let engines = try records(
            "SELECT ENGINE FROM information_schema.ENGINES WHERE SUPPORT IN ('YES', 'DEFAULT') ORDER BY ENGINE"
        ).compactMap { $0["ENGINE"] }
        let charsets = try records(
            "SELECT CHARACTER_SET_NAME, DEFAULT_COLLATE_NAME FROM information_schema.CHARACTER_SETS ORDER BY CHARACTER_SET_NAME")
        // MariaDB has collations that go with several character sets, and names no one set for them.
        let collations = try records(
            """
            SELECT COLLATION_NAME, MIN(CHARACTER_SET_NAME) AS CHARACTER_SET_NAME, COUNT(*) AS SETS
            FROM information_schema.COLLATIONS WHERE COLLATION_NAME IS NOT NULL
            GROUP BY COLLATION_NAME ORDER BY COLLATION_NAME
            """)
        return [
            .init(id: "engine", label: "Engine", values: engines.map { .init($0) }),
            .init(
                id: "charset", label: "Character Set",
                values: charsets.compactMap { row in
                    row["CHARACTER_SET_NAME"].map { name in
                        .init(name, sets: row["DEFAULT_COLLATE_NAME"].map { ["collation": $0] } ?? [:])
                    }
                }),
            .init(
                id: "collation", label: "Collation",
                values: collations.compactMap { row in
                    row["COLLATION_NAME"].map { name in
                        let charset = row["SETS"] == "1" ? row["CHARACTER_SET_NAME"] : nil
                        return .init(name, sets: charset.map { ["charset": $0] } ?? [:])
                    }
                }),
        ]
    }

    func ddl(for object: CatalogObject) async throws -> String {
        try await reading {
            let name = Self.qualified(object.schema, object.name)
            let statements: [String]
            switch object.kind {
            case .table:
                statements = try [self.created("TABLE", name)] + self.triggers(of: object).map(\.definition)
            case .view: statements = [try self.created("VIEW", name)]
            case .function: statements = [try self.created("FUNCTION", name)]
            case .procedure: statements = [try self.created("PROCEDURE", name)]
            case .materializedView, .foreignTable:
                throw DatabaseError(kind: .query, message: "MySQL has no \(object.kind.rawValue)s.")
            }
            return statements.map { $0 + ";\n" }.joined(separator: "\n")
        }
    }

    func viewDefinition(of object: CatalogObject) async throws -> ViewDefinition {
        guard object.kind == .view else {
            throw DatabaseError(kind: .query, message: "MySQL cannot replace a \(object.kind.rawValue).")
        }
        return try await reading {
            let created = try self.created("VIEW", Self.qualified(object.schema, object.name))
            guard let definition = MySQLViewStatement.definition(of: created) else {
                throw DatabaseError(kind: .query, message: "The server's definition of \(object.name) cannot be edited.")
            }
            return definition
        }
    }

    /// Writes nothing of its own. Rights given on a view alone stay with its old name, so one that has any keeps that. The server also
    /// keeps those of a dropped one, for the next that has its name.
    func script(renaming object: CatalogObject, to name: String) async throws -> String? {
        guard object.kind == .view else { return nil }
        return try await reading {
            let (lost, gained): (String?, String?)
            do {
                (lost, gained) = (
                    try self.users(withRightsOn: object.name, in: object.schema), try self.users(withRightsOn: name, in: object.schema))
            } catch let error as DatabaseError where error.kind == .query {
                throw DatabaseError(
                    kind: .query, message: "Rights given on this view alone would be lost, and this user may not see whether there are any.")
            }
            if let lost { throw DatabaseError(kind: .query, message: "Rights given on this view alone would be lost: \(lost).") }
            if let gained {
                throw DatabaseError(kind: .query, message: "There are rights left on the name \(name), which would apply to this view: \(gained).")
            }
            return nil
        }
    }

    /// A table is renamed all the same, unlike a view: many users may not see these rights, and could rename none.
    func warning(renaming object: CatalogObject, to name: String) async throws -> String? {
        guard object.kind == .table else { return nil }
        return try await reading {
            // To such a server they are one name, and the rights stay.
            if object.name.lowercased() == name.lowercased(),
                try self.records("SELECT @@lower_case_table_names AS FOLDS").first?["FOLDS"] != "0"
            {
                return nil
            }
            do {
                let lost = try self.users(withRightsOn: object.name, in: object.schema).map {
                    "Permissions given on this table alone stay with the name \(object.name), and apply to the next table that gets it: \($0)."
                }
                let gained = try self.warning(ofRightsLeftOn: name, in: object.schema, for: .table)
                let warnings = [lost, gained].compactMap { $0 }
                return warnings.isEmpty ? nil : warnings.joined(separator: "\n\n")
            } catch let error as DatabaseError where error.kind == .query {
                return "Permissions given on a table alone stay with its name. This user may not see whether there are any on "
                    + "\(object.name), which would be lost, or on \(name), which would apply to this table."
            }
        }
    }

    /// The rights given on a dropped table or view alone wait for the next of either that has its name.
    func warning(creating object: CatalogObject) async throws -> String? {
        try await reading {
            do {
                return try self.warning(ofRightsLeftOn: object.name, in: object.schema, for: object.kind)
            } catch let error as DatabaseError where error.kind == .query {
                return "Permissions given on a table or a view alone stay with its name when it is dropped. This user may not see whether "
                    + "there are any on \(object.name), which would apply to this \(object.kind.rawValue)."
            }
        }
    }

    /// The rights given on a dropped database wait for the next of its name. Those given on a pattern that only
    /// takes it in, such as `shop%`, are not left over: they are meant for databases still to be made.
    func warning(creatingDatabase name: String) async throws -> String? {
        // The server refuses to make it again, and the rights are in use. Not everyone who may make one may list them.
        if (try? await databases())?.contains(name) == true { return nil }
        return try await reading {
            do {
                // `_` is a wildcard there, so a careful grant has it as `\_`.
                let plain = ["_", "%"].reduce("Db") { "REPLACE(\($0), \(Self.literal("\\" + $1)), \(Self.literal($1)))" }
                return try self.users("FROM mysql.db WHERE \(Self.matches(plain, Self.literal(name)))").map {
                    "There are permissions left on the name \(name), which will apply to this database: \($0)."
                }
            } catch let error as DatabaseError where error.kind == .query {
                return "Permissions given on a database stay with its name when it is dropped. This user may not see whether "
                    + "there are any on \(name), which would apply to this database."
            }
        }
    }

    private func warning(ofRightsLeftOn name: String, in schema: String?, for kind: CatalogObject.Kind) throws -> String? {
        try users(withRightsOn: name, in: schema).map {
            "There are permissions left on the name \(name), which will apply to this \(kind.rawValue): \($0)."
        }
    }

    /// Who was given rights on a table or a view alone, or on columns of it. They go by its name, whether or not it is there.
    private func users(withRightsOn name: String, in schema: String?) throws -> String? {
        try users(
            """
            FROM mysql.tables_priv WHERE \(Self.matches("Db", schema.map(Self.literal) ?? "DATABASE()"))
              AND \(Self.matches("Table_name", Self.literal(name)))
            """)
    }

    /// A server that ignores the case of names can have one in lower case.
    private static func matches(_ column: String, _ value: String) -> String {
        "(\(column) = \(value) OR (@@lower_case_table_names <> 0 AND LOWER(\(column)) = LOWER(\(value))))"
    }

    /// The users in these rows of a table of rights, for a message; nil where there are none.
    private func users(_ rows: String) throws -> String? {
        let users = try records("SELECT * \(rows)").map { "\($0["USER"] ?? "")@\($0["HOST"] ?? "")" }.sorted()
        guard !users.isEmpty else { return nil }
        // An alert is as tall as its text: with them all, its buttons could be below the screen.
        let (named, others) = (users.prefix(10).joined(separator: ", "), users.count - 10)
        return others > 0 ? "\(named) and \(others) more" : named
    }

    /// A routine runs with the SQL mode it was made in, so the one it had is
    /// kept. Dropping it takes the rights given on it alone.
    func routine(_ object: CatalogObject) async throws -> RoutineDefinition {
        let sql = try await ddl(for: object)
        return try await reading {
            let kind = object.kind.rawValue
            let record = try self.records("SHOW CREATE \(kind.uppercased()) \(Self.qualified(object.schema, object.name))").first
            let warning: String?
            do {
                let me = try self.records("SELECT CURRENT_USER() AS ME").first?["ME"]
                let users = try self.records(
                    """
                    SELECT * FROM mysql.procs_priv WHERE Db = \(object.schema.map(Self.literal) ?? "DATABASE()")
                      AND Routine_name = \(Self.literal(object.name)) AND Routine_type = '\(kind.uppercased())'
                    """
                ).map { "\($0["USER"] ?? "")@\($0["HOST"] ?? "")" }.filter { $0 != me }.sorted()
                // Whoever makes a routine is given the rights on it.
                warning = users.isEmpty ? nil : "Rights given on this \(kind) alone are lost: \(users.joined(separator: ", "))."
            } catch let error as DatabaseError where error.kind == .query {
                warning = "Rights given on this \(kind) alone are lost. This user may not see whether there are any."
            }
            return RoutineDefinition(
                sql: sql, settings: record?["SQL_MODE"].map { ["SET sql_mode = \(Self.string($0))"] } ?? [],
                warnings: [warning].compactMap { $0 })
        }
    }

    /// Makes it under another name first: once the old one is dropped, an
    /// error in the new one would leave neither.
    func prepare(
        changing routine: CatalogObject, from original: RoutineDefinition, to definition: String
    ) async throws {
        let trial = "ttyrant_check"
        guard let sql = SQLDialect.mysql.routineStatement(definition, named: trial) else {
            throw DatabaseError(kind: .query, message: "The statement does not say which \(routine.kind.rawValue) it makes.")
        }
        let drop = "DROP \(routine.kind.rawValue.uppercased()) IF EXISTS \(Self.quoted(trial))"
        for setting in original.settings { _ = try await run(setting, rowLimit: 1) }
        // One may be left from a connection that was lost.
        _ = try await run(drop, rowLimit: 1)
        do {
            _ = try await run(sql, rowLimit: 1)
        } catch {
            _ = try? await run(drop, rowLimit: 1)
            throw (error as? DatabaseError)?.moved(from: sql, to: definition) ?? error
        }
        _ = try await run(drop, rowLimit: 1)
    }

    /// The triggers after the rows, which they would change.
    func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows {
        try await reading {
            let made = try self.created("TABLE", Self.qualified(table.schema, table.name))
            let triggers = try self.triggers(of: table).map(\.definition)
            return TableScriptAroundRows(before: made + ";\n", after: triggers.map(MySQLDelimiter.ended).joined(separator: "\n"))
        }
    }

    /// The functions and procedures of the database it is on.
    func routines() throws -> [CatalogNode] {
        let parameters = try records(
            """
            SELECT * FROM information_schema.PARAMETERS
            WHERE SPECIFIC_SCHEMA = DATABASE() AND ORDINAL_POSITION > 0 ORDER BY ORDINAL_POSITION
            """)
        // A function and a procedure may share a name.
        let byRoutine = Dictionary(grouping: parameters) { [$0["ROUTINE_TYPE"], $0["SPECIFIC_NAME"]] }
        return try records(
            """
            SELECT ROUTINE_NAME, ROUTINE_TYPE, SPECIFIC_NAME, DTD_IDENTIFIER FROM information_schema.ROUTINES
            WHERE ROUTINE_SCHEMA = DATABASE() AND ROUTINE_TYPE IN ('FUNCTION', 'PROCEDURE')
            ORDER BY ROUTINE_NAME, ROUTINE_TYPE
            """
        ).map { routine in
            // None can be left out: MySQL has no defaults for them.
            let parameters = (byRoutine[[routine["ROUTINE_TYPE"], routine["SPECIFIC_NAME"]]] ?? []).map { parameter in
                RoutineParameter(
                    name: parameter["PARAMETER_NAME"], type: parameter["DTD_IDENTIFIER"] ?? "",
                    mode: parameter["PARAMETER_MODE"].flatMap { $0 == "IN" ? nil : $0 })
            }
            let arguments = parameters.map { [$0.mode, $0.name, $0.type].compactMap { $0 }.joined(separator: " ") }
            let isProcedure = routine["ROUTINE_TYPE"] == "PROCEDURE"
            return CatalogNode(
                name: routine["ROUTINE_NAME"] ?? "", kind: isProcedure ? "procedure" : "function",
                detail: isProcedure ? nil : routine["DTD_IDENTIFIER"], signature: arguments.joined(separator: ", "),
                parameters: parameters)
        }
    }

    // MARK: Asking

    func reading<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let stop = StopRequest()
        return try await withTaskCancellationHandler {
            try await onQueue {
                self.stopRequest = stop
                defer { self.stopRequest = nil }
                return try self.withinLimits(body)
            }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    /// The rows by column name, in upper case, without the ones that are NULL.
    func records(_ sql: String) throws -> [[String: String]] {
        guard let result = try runBlocking(sql, rowLimit: .max).first else { return [] }
        let names = result.columns.map { $0.name.uppercased() }
        return result.rows.map { row in
            Dictionary(zip(names, row).compactMap { name, value in value.map { (name, $0) } }, uniquingKeysWith: { $1 })
        }
    }

    /// What `SHOW CREATE` says, in the one column that holds the statement.
    private func created(_ kind: String, _ name: String) throws -> String {
        let record = try records("SHOW CREATE \(kind) \(name)").first ?? [:]
        let column = kind == "TRIGGER" ? "SQL ORIGINAL STATEMENT" : "CREATE \(kind)"
        // NULL for a routine whose body this user may not read.
        guard let statement = record[column] else {
            throw DatabaseError(kind: .query, message: "The server does not let this user see how \(name) is defined.")
        }
        // A body of one statement, made in a run of several, is kept with the
        // semicolon that ended it. A second one after it would be an error.
        var end = statement.endIndex
        while end > statement.startIndex {
            let before = statement.index(before: end)
            guard statement[before] == ";" || statement[before].isWhitespace else { break }
            end = before
        }
        return String(statement[..<end])
    }

    static func quoted(_ name: String) -> String { "`" + name.replacingOccurrences(of: "`", with: "``") + "`" }

    static func qualified(_ schema: String?, _ name: String) -> String {
        return (schema.map { quoted($0) + "." } ?? "") + quoted(name)
    }

    /// In hexadecimal, which reads the same whatever the session's SQL mode
    /// makes of backslashes.
    static func literal(_ text: String) -> String {
        "_utf8mb4 X'" + text.utf8.map { String(format: "%02X", $0) }.joined() + "'"
    }

    // MARK: Reading a table

    private func description(of table: CatalogObject) throws -> TableDescription {
        let schema = table.schema.map(Self.literal) ?? "DATABASE()"
        let name = Self.literal(table.name)
        let here = "TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(name)"
        guard let about = try records("SELECT * FROM information_schema.TABLES WHERE \(here)").first else {
            throw Self.missing(table)
        }
        let isView = about["TABLE_TYPE"]?.hasSuffix("VIEW") == true
        let collation = about["TABLE_COLLATION"]

        var description = TableDescription(
            columns: try records("SELECT * FROM information_schema.COLUMNS WHERE \(here) ORDER BY ORDINAL_POSITION")
                .map { column($0, tableCollation: collation) })
        // A view's comment is the word VIEW.
        description.comment = isView ? nil : about["TABLE_COMMENT"].flatMap(Self.unlessEmpty)
        if let engine = about["ENGINE"] {
            description.options.append(.init(id: "engine", label: "Engine", value: engine))
        }
        if let collation {
            // A collation's name starts with its character set's.
            let charset = String(collation.prefix { $0 != "_" })
            description.options.append(.init(id: "charset", label: "Character Set", value: charset))
            description.options.append(.init(id: "collation", label: "Collation", value: collation))
        }

        let constraints = try records("SELECT * FROM information_schema.TABLE_CONSTRAINTS WHERE \(here)")
        let enforcing = Set(
            constraints.filter { ["PRIMARY KEY", "UNIQUE"].contains($0["CONSTRAINT_TYPE"]) }
                .compactMap { $0["CONSTRAINT_NAME"] })
        description.indexes = try indexes(here, enforcing: enforcing)
        if description.indexes.contains(where: { $0.method == "fulltext" }) {
            try readParsers(&description.indexes, from: created("TABLE", Self.qualified(table.schema, table.name)))
        }
        for (place, index) in description.indexes.enumerated() where index.constraint != nil {
            let columns = index.parts.compactMap { part -> String? in
                guard case .column(let column) = part.term, part.prefixLength == nil else { return nil }
                return column
            }
            if index.name == "PRIMARY" {
                description.primaryKey = .init(
                    name: index.name,
                    columns: index.parts.compactMap { if case .column(let column) = $0.term { column } else { nil } })
            } else if columns.count == index.parts.count {
                description.uniqueConstraints.append(.init(name: index.name, columns: columns))
            } else {
                // Unique on part of a column, or on an expression, is only an index.
                description.indexes[place].constraint = nil
            }
        }
        description.checks = try checks(constraints, schema: schema, table: table.name)
        description.foreignKeys = try foreignKeys(schema: schema, table: name)
        description.triggers = try triggers(of: table)
        return description
    }

    static func missing(_ table: CatalogObject) -> DatabaseError {
        ownError("There is no \(table.kind.rawValue) \(table.name).")
    }

    private static func unlessEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }

    private func column(_ record: [String: String], tableCollation: String?) -> TableDescription.Column {
        let extra = record["EXTRA"] ?? ""
        let words = extra.uppercased()
        let type = record["COLUMN_TYPE"] ?? ""
        let generation: TableDescription.Column.Generation? =
            if words.contains("AUTO_INCREMENT") {
                .autoIncrement
            } else if let expression = record["GENERATION_EXPRESSION"].flatMap(Self.unlessEmpty) {
                .expression(expressionText(expression), isStored: words.contains("STORED") || words.contains("PERSISTENT"))
            } else {
                nil
            }
        let onUpdate = extra.range(of: "on update ", options: .caseInsensitive).map {
            extra[$0.upperBound...].replacingOccurrences(of: " INVISIBLE", with: "")
        }
        let attributes = [
            record["SRS_ID"].map { "SRID \($0)" }, words.contains("INVISIBLE") ? "INVISIBLE" : nil,
        ].compactMap { $0 }.joined(separator: " ")
        return .init(
            name: record["COLUMN_NAME"] ?? "", type: type, isNullable: record["IS_NULLABLE"] == "YES",
            defaultValue: generation == nil
                ? record["COLUMN_DEFAULT"].flatMap { defaultValue($0, type: type, isExpression: words.contains("DEFAULT_GENERATED")) }
                : nil,
            generation: generation, onUpdate: onUpdate,
            collation: record["COLLATION_NAME"].flatMap { $0 == tableCollation ? nil : $0 },
            comment: record["COLUMN_COMMENT"].flatMap(Self.unlessEmpty), attributes: Self.unlessEmpty(attributes))
    }

    /// The default as SQL. MariaDB gives it so; MySQL gives a constant as
    /// its bare value.
    private func defaultValue(_ value: String, type: String, isExpression: Bool) -> String? {
        if isMariaDB { return value == "NULL" ? nil : value }
        if isExpression {
            // Only the current time may stand without parentheses.
            return value.uppercased().hasPrefix("CURRENT_TIMESTAMP") ? value : "(\(expressionText(value)))"
        }
        let word = type.lowercased().prefix { $0.isLetter }
        // MySQL 5.7 does not mark it as an expression; no date is written so.
        if ["timestamp", "datetime"].contains(word), value.uppercased().hasPrefix("CURRENT_TIMESTAMP") { return value }
        let numbers = ["tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "float", "double", "year"]
        if numbers.contains(String(word)) || word == "bit" { return value }
        if ["binary", "varbinary"].contains(word), value.hasPrefix("0x") { return value }
        return Self.string(value)
    }

    /// A string in quotes, for where hexadecimal will not do.
    static func string(_ text: String) -> String {
        "'" + text.escaping(["\\": "\\\\", "'": "''", "\0": "\\0"]) + "'"
    }

    /// An expression as SQL: MySQL keeps it with its quotes and backslashes
    /// escaped once more.
    private func expressionText(_ stored: String) -> String {
        guard !isMariaDB else { return stored }
        var text = ""
        var isEscaped = false
        for character in stored {
            if isEscaped {
                text.append(character == "n" ? "\n" : character == "r" ? "\r" : character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else {
                text.append(character)
            }
        }
        return text
    }

    private func indexes(_ here: String, enforcing: Set<String>) throws -> [TableDescription.Index] {
        var indexes: [TableDescription.Index] = []
        let rows = try records(
            "SELECT * FROM information_schema.STATISTICS WHERE \(here) ORDER BY INDEX_NAME, SEQ_IN_INDEX")
        for row in rows {
            let name = row["INDEX_NAME"] ?? ""
            if indexes.last?.name != name {
                indexes.append(
                    .init(
                        name: name, parts: [], isUnique: row["NON_UNIQUE"] == "0",
                        method: (row["INDEX_TYPE"] ?? "").lowercased(), constraint: enforcing.contains(name) ? name : nil,
                        comment: row["INDEX_COMMENT"].flatMap(Self.unlessEmpty),
                        // MariaDB's word for it is IGNORED.
                        attributes: row["IS_VISIBLE"] == "NO" ? "INVISIBLE" : row["IGNORED"] == "YES" ? "IGNORED" : nil,
                        isInUse: row["IS_VISIBLE"] != "NO" && row["IGNORED"] != "YES"))
            }
            // A spatial index says 32 for a length it does not have.
            let length = row["INDEX_TYPE"] == "SPATIAL" ? nil : row["SUB_PART"].flatMap { Int($0) }
            indexes[indexes.count - 1].parts.append(
                .init(
                    row["COLUMN_NAME"].map { .column($0) } ?? .expression(expressionText(row["EXPRESSION"] ?? "")),
                    isDescending: row["COLLATION"] == "D", prefixLength: length))
        }
        return indexes
    }

    /// The parser a full-text index is made with, such as `ngram`, which only
    /// the table's own statement tells, on the index's line.
    private func readParsers(_ indexes: inout [TableDescription.Index], from statement: String) {
        let lines = statement.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        for place in indexes.indices where indexes[place].method == "fulltext" {
            let start = "FULLTEXT KEY \(Self.quoted(indexes[place].name)) "
            guard let line = lines.first(where: { $0.hasPrefix(start) }),
                let parser = line.range(of: "WITH PARSER `[^`]+`", options: .regularExpression)
            else { continue }
            indexes[place].attributes = [indexes[place].attributes, String(line[parser])].compactMap { $0 }
                .joined(separator: " ")
        }
    }

    private func checks(_ constraints: [[String: String]], schema: String, table: String) throws -> [TableDescription.Check] {
        let checks = constraints.filter { $0["CONSTRAINT_TYPE"] == "CHECK" }
        // MySQL before 8.0.16 has neither checks nor the table that lists them.
        guard !checks.isEmpty else { return [] }
        let clauses = try records(
            "SELECT * FROM information_schema.CHECK_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = \(schema)"
        // MariaDB's names are only each table's own, and it says which table.
        ).filter { $0["TABLE_NAME"] == nil || $0["TABLE_NAME"] == table }
        return checks.map { check in
            let name = check["CONSTRAINT_NAME"] ?? ""
            let clause = clauses.first { $0["CONSTRAINT_NAME"] == name }?["CHECK_CLAUSE"] ?? ""
            return .init(name: name, expression: expressionText(clause), isEnforced: check["ENFORCED"] != "NO")
        }.sorted { $0.name < $1.name }
    }

    private func foreignKeys(schema: String, table: String) throws -> [TableDescription.ForeignKey] {
        let rules = try records(
            """
            SELECT * FROM information_schema.REFERENTIAL_CONSTRAINTS
            WHERE CONSTRAINT_SCHEMA = \(schema) AND TABLE_NAME = \(table)
            """)
        var keys: [TableDescription.ForeignKey] = []
        let rows = try records(
            """
            SELECT * FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(table) AND REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY CONSTRAINT_NAME, ORDINAL_POSITION
            """)
        for row in rows {
            let name = row["CONSTRAINT_NAME"] ?? ""
            if keys.last?.name != name {
                let rule = rules.first { $0["CONSTRAINT_NAME"] == name }
                keys.append(
                    .init(
                        name: name, columns: [], referencedSchema: row["REFERENCED_TABLE_SCHEMA"],
                        referencedTable: row["REFERENCED_TABLE_NAME"] ?? "", referencedColumns: [],
                        onDelete: rule?["DELETE_RULE"] ?? "NO ACTION", onUpdate: rule?["UPDATE_RULE"] ?? "NO ACTION"))
            }
            keys[keys.count - 1].columns.append(row["COLUMN_NAME"] ?? "")
            keys[keys.count - 1].referencedColumns.append(row["REFERENCED_COLUMN_NAME"] ?? "")
        }
        return keys
    }

    /// In the order they run, which making them again in turn keeps.
    private func triggers(of table: CatalogObject) throws -> [TableDescription.Trigger] {
        try records(
            """
            SELECT * FROM information_schema.TRIGGERS
            WHERE EVENT_OBJECT_SCHEMA = \(table.schema.map(Self.literal) ?? "DATABASE()")
              AND EVENT_OBJECT_TABLE = \(Self.literal(table.name))
            ORDER BY EVENT_MANIPULATION, ACTION_TIMING, ACTION_ORDER
            """
        ).map { row in
            let name = row["TRIGGER_NAME"] ?? ""
            return .init(name: name, definition: try created("TRIGGER", Self.qualified(row["TRIGGER_SCHEMA"], name)))
        }
    }
}

// MARK: - Duplicating a table

extension MySQLConnection {
    /// `LIKE` leaves out foreign keys, triggers and where the counter is. A
    /// `CREATE` cannot be rolled back here, so the copy is dropped when what
    /// comes after it fails.
    func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
        try await reading {
            let original = Self.qualified(table.schema, table.name)
            let name = Self.qualified(table.schema, copy.name)
            let description = try self.description(of: table)
            // As mysqldump does: a zero in an `AUTO_INCREMENT` column kept,
            // dates of zeros let in, and keys to rows that are not there.
            let mode = "SET sql_mode = 'NO_AUTO_VALUE_ON_ZERO'"
            var setup = [mode, "SET foreign_key_checks = 0"]
            // Otherwise nobody could write to the original until its rows are
            // copied. The server refuses it with the old statement-based log.
            let log = try self.records("SHOW VARIABLES LIKE 'binlog_format'").first?["VALUE"]
            if log?.uppercased() != "STATEMENT" { setup.append("SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED") }

            var finish: [String] = []
            if copy.includesRows {
                // By name, as `*` leaves out invisible ones. A computed column computes its own.
                let columns = description.columns.filter { if case .expression? = $0.generation { false } else { true } }
                    .map { Self.quoted($0.name) }.joined(separator: ", ")
                finish.append("INSERT INTO \(name) (\(columns)) SELECT \(columns) FROM \(original)")
                // A number the new rows are past already is ignored.
                let made = try self.created("TABLE", original)
                if let counter = made.firstMatch(of: /\n\) [^'\n]*?\bAUTO_INCREMENT=(\d+)/) {
                    finish.append("ALTER TABLE \(name) AUTO_INCREMENT = \(counter.1)")
                }
            }
            if copy.parts.contains(.foreignKeys), !description.foreignKeys.isEmpty {
                let here = try self.records("SELECT DATABASE() AS NAME, @@lower_case_table_names AS FOLDS").first ?? [:]
                let schema = table.schema ?? here["NAME"]
                func isSame(_ one: String?, _ other: String?) -> Bool {
                    here["FOLDS"] == "0" ? one == other : one?.lowercased() == other?.lowercased()
                }
                func list(_ names: [String]) -> String { names.map(Self.quoted).joined(separator: ", ") }
                // Unnamed: a key's name is the database's only one, and the server gives the copy's its own.
                let keys = description.foreignKeys.map { key in
                    // A key into the table itself is one into the copy itself.
                    let isOwn = isSame(key.referencedTable, table.name) && isSame(key.referencedSchema, schema)
                    let target = isOwn ? name : Self.qualified(key.referencedSchema, key.referencedTable)
                    return "ADD FOREIGN KEY (\(list(key.columns))) REFERENCES \(target) (\(list(key.referencedColumns)))"
                        + " ON DELETE \(key.onDelete) ON UPDATE \(key.onUpdate)"
                }
                finish.append("ALTER TABLE \(name) \(keys.joined(separator: ", "))")
            }
            if copy.parts.contains(.triggers) {
                let schema = table.schema.map(Self.literal) ?? "DATABASE()"
                let triggers = try self.records(
                    "SELECT * FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = \(schema) ORDER BY EVENT_MANIPULATION, ACTION_TIMING, ACTION_ORDER")
                // A trigger's name, too, is the database's only one.
                var taken = Set(triggers.compactMap { $0["TRIGGER_NAME"]?.lowercased() })
                let own = Set(description.triggers.map(\.name))
                for trigger in triggers {
                    guard let old = trigger["TRIGGER_NAME"], own.contains(old), let body = trigger["ACTION_STATEMENT"],
                        let timing = trigger["ACTION_TIMING"], let event = trigger["EVENT_MANIPULATION"]
                    else { continue }
                    let new = TableDuplicate.freeName(for: old) { taken.contains($0.lowercased()) }
                    taken.insert(new.lowercased())
                    var definer = ""
                    if let user = trigger["DEFINER"], let at = user.lastIndex(of: "@") {
                        definer = "DEFINER = \(Self.quoted(String(user[..<at])))@\(Self.quoted(String(user[user.index(after: at)...]))) "
                    }
                    // It runs in the mode it was made in.
                    finish.append("SET sql_mode = \(Self.string(trigger["SQL_MODE"] ?? ""))")
                    finish.append(
                        "CREATE \(definer)TRIGGER \(Self.qualified(table.schema, new)) \(timing) \(event) ON \(name) FOR EACH ROW \(body)")
                    finish.append(mode)
                }
            }
            func script(_ statements: [String]) -> String {
                statements.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ";").union(.whitespacesAndNewlines)) + ";\n" }.joined()
            }
            return TableDuplicateScript(
                setup: script(setup), create: "CREATE TABLE \(name) LIKE \(original)", finish: script(finish),
                undo: "DROP TABLE IF EXISTS \(name)")
        }
    }
}
