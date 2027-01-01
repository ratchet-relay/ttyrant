import DatabaseDriver
import Foundation

/// Changing the rows a query gave.
extension SQLServerConnection {
    func editability(of result: QueryResult) async throws -> RowEditability {
        guard let source = result.source else { return .readOnly("it is not known where these rows are from") }
        let read: [String]
        do {
            read = try EditableQuery.table(in: source.sql, dialect: .sqlServer)
        } catch let refusal as EditableQuery.Refusal {
            return .readOnly(refusal.reason)
        }
        guard !isBefore2016 else { return .readOnly("rows can be edited in SQL Server 2016 and newer only") }
        // By a later statement of the same script.
        guard try await onQueue({ self.whereNamesLand }) == source.session else {
            return .readOnly("the session's database or user has changed since the query ran")
        }
        let name = read.last ?? ""
        let place = SQLServerDriver.quoted(read.map { $0.isEmpty ? "" : Self.bracketed($0) }.joined(separator: "."), prefix: "N")
        let found = try await self.read(
            """
            declare @id int = object_id(\(place));
            select source_server, source_database, source_schema, source_table, source_column, error_message, db_name() own_database, @@textsize text_size
            from sys.dm_exec_describe_first_result_set(\(SQLServerDriver.quoted(source.sql, prefix: "N")), null, 1)
            where is_hidden = 0 or error_number is not null order by column_ordinal;

            select rtrim(o.type) type, o.is_ms_shipped, s.name schema_name, o.name,
                   (select count(*) from sys.triggers where parent_id = @id and is_instead_of_trigger = 1 and is_disabled = 0) replacing_triggers
            from sys.all_objects o join sys.schemas s on s.schema_id = o.schema_id where o.object_id = @id;

            select * from sys.tables where object_id = @id;

            -- The server's own types first: a vector has the system type of a varbinary.
            select c.name, case when t.is_user_defined = 0 and t.name <> 'sysname' then t.name when t.is_assembly_type = 1 then 'udt'
                     else isnull(b.name, 'udt') end type_name, c.max_length, c.precision, c.scale,
                   c.is_identity, c.is_computed, c.generated_always_type, c.encryption_type, c.collation_name, c.default_object_id,
                   columnproperty(c.object_id, c.name, 'IsDeterministic') is_deterministic,
                   case when c.is_masked = 1 and isnull(has_perms_by_name(null, 'DATABASE', 'UNMASK'), 0) = 0
                     and isnull(has_perms_by_name(\(place), 'OBJECT', 'UNMASK', c.name, 'COLUMN'), 0) = 0 then 1 else 0 end is_hidden
            from sys.all_columns c left join sys.types t on t.user_type_id = c.user_type_id left join sys.types b on b.user_type_id = c.system_type_id
            where c.object_id = @id;
            """
        ).map(Self.records)
        guard found.count == 4 else { throw Self.unreadable }
        let shown = found[0]
        if let problem = shown.first?["error_message"] { return .readOnly("the server cannot say where these rows are from: \(problem)") }
        guard let first = shown.first(where: { $0["source_table"] != nil }), shown.count == result.columns.count else {
            return .readOnly("the result shows no column of a table")
        }
        guard first["source_server"] == nil, first["source_database"] == first["own_database"] else {
            return .readOnly("“\(name)” is in another database")
        }
        // Of a view or a synonym, the server gives the table that is behind it.
        guard let object = found[1].first, let about = found[2].first, object["type"] == "U",
            shown.allSatisfy({ $0["source_table"] == nil || ($0["source_table"] == object["name"] && $0["source_schema"] == object["schema_name"]) })
        else {
            let kinds = ["V": "a view", "SN": "a synonym"]
            return .readOnly("“\(name)” is \(kinds[found[1].first?["type"] ?? ""] ?? "not a table")")
        }
        guard object["is_ms_shipped"] != "1" else { return .readOnly("“\(name)” is the server's own table") }
        guard about["is_external"] != "1" else { return .readOnly("“\(name)” is an external table") }
        guard about["temporal_type"] != "1", about["ledger_type"] != "1" else { return .readOnly("“\(name)” holds the history of another table") }
        // It takes no locks, and no savepoint.
        guard about["is_memory_optimized"] != "1" else { return .readOnly("“\(name)” is memory-optimized, and its rows cannot be locked") }
        // The server counts the row as changed, whatever the trigger did in its place.
        guard object["replacing_triggers"] == "0" else {
            return .readOnly("“\(name)” has an INSTEAD OF trigger, so the server does not tell what is saved")
        }
        guard shown.first?["text_size"] == "2147483647" else { return .readOnly("the session's TEXTSIZE cuts long values") }

        let table = CatalogObject(kind: .table, schema: object["schema_name"], name: object["name"] ?? name)
        let made = Dictionary(found[3].map { ($0["name"] ?? "", $0) }, uniquingKeysWith: { first, _ in first })
        var description = try await describe(table)
        for place in description.columns.indices {
            // What a user's own type is made from: that says how a value is written.
            guard let column = made[description.columns[place].name], column["type_name"] != "vector" else { continue }
            description.columns[place].type = Self.plainType(column)
        }
        let types = Dictionary(description.columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
        // The row found by what is shown of one would be another row.
        for place in description.columns.indices where made[description.columns[place].name]?["is_hidden"] == "1" {
            description.columns[place].type = Self.masked
        }
        let editability = EditableRows.editability(of: table, description, names: shown.map { $0["source_column"] }) { type in
            switch type {
            case "float", "real": "has a type whose values are rounded"
            case "sql_variant": "has a type that cannot be compared"
            case Self.encrypted: "is encrypted"
            case Self.masked: "is masked for this login"
            default: nil
            }
        }
        guard case .editable(var rows) = editability else { return editability }
        rows.session = source.session
        /// Why a column takes no value.
        func refusal(_ column: Record) -> String? {
            let name = column["name"] ?? ""
            // The description has it from the definition, which not every login may see.
            if column["is_computed"] == "1" { return "“\(name)” is computed by the table" }
            if column["is_identity"] == "1" { return "“\(name)” is numbered by the server" }
            if column["type_name"] == "timestamp" || column["generated_always_type"] != "0" { return "“\(name)” is set by the server" }
            if column["encryption_type"] != nil { return "“\(name)” is encrypted" }
            if column["type_name"] == "sql_variant" { return "“\(name)” is a sql_variant, whose values cannot be shown" }
            return nil
        }
        for place in rows.columns.indices {
            guard let column = rows.columns[place].flatMap({ made[$0.name] }) else { continue }
            if let type = types[column["name"] ?? ""] { rows.columns[place]?.type = type }
            if let reason = refusal(column) { rows.columns[place]?.readOnlyReason = reason }
            rows.columns[place]?.changesByItself = column["is_computed"] == "1" && column["is_deterministic"] != "1"
            if ["char", "varchar", "text"].contains(column["type_name"]) { rows.columns[place]?.collation = column["collation_name"] }
        }
        // One with a default that is bound to it has that in no other way.
        rows.missingFromNewRows.removeAll { name in
            guard let column = made[name] else { return false }
            return column["is_computed"] == "1" || column["type_name"] == "timestamp" || column["generated_always_type"] != "0" || column["default_object_id"] != "0"
        }
        return .editable(rows)
    }

    private static let encrypted = "(encrypted)", masked = "(masked)"

    private static func plainType(_ column: Record) -> String {
        guard column["encryption_type"] == nil else { return encrypted }
        func number(_ name: String) -> Int { column[name].flatMap(Int.init) ?? 0 }
        return SQLServerType(
            name: column["type_name"] ?? "udt", maxLength: number("max_length"), precision: number("precision"), scale: number("scale")
        ).written
    }

    // MARK: The statements

    func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript {
        let script = try Self.rowSyntax.script(for: changes, in: rows, session: try await onQueue { self.whereNamesLand })
        try await check(changes, in: rows)
        return script
    }

    /// Asks the server about what was typed, before anything is saved: a value that is not of its column's type would end the
    /// transaction the user has open, and a character that a `varchar` cannot hold would become another one without a word.
    private func check(_ changes: [RowChange], in rows: EditableRows) async throws {
        var checks: [(change: Int, problem: String, sql: String)] = []
        for (place, change) in changes.enumerated() {
            let values: [RowChange.Value]
            switch change {
            case .update(let row, let set):
                // By their bytes, as the statements are: to Swift, an accent written in two ways is one string.
                values = set.filter { !row.indices.contains($0.column) || row[$0.column].map { Array($0.utf8) } != $0.text.map { Array($0.utf8) } }
            case .insert(let set): values = set
            case .delete: continue
            }
            for value in values {
                guard let text = value.text, rows.columns.indices.contains(value.column), let column = rows.columns[value.column] else { continue }
                if let collation = column.collation, text.utf8.contains(where: { $0 > 127 }) {
                    let literal = SQLServerDriver.quoted(text, prefix: "N")
                    checks.append((
                        place, "\(column.name): “\(text)” has characters that the column cannot hold.",
                        """
                        case when convert(nvarchar(max), convert(varchar(max), \(literal) collate \(collation))) collate Latin1_General_100_BIN2
                             = \(literal) then 0 else 1 end
                        """))
                } else if Self.checkedTypes.contains(Self.word(column.type)), let literal = try? Self.literal(text, column) {
                    checks.append((
                        place, "\(column.name): “\(text)” is not a value that \(column.type) can hold.",
                        "case when try_convert(\(column.type), \(literal)) is null then 1 else 0 end"))
                }
            }
        }
        for start in stride(from: 0, to: checks.count, by: 500) {
            let rows = checks.indices[start..<min(start + 500, checks.count)].map { "(\($0), \(checks[$0].sql))" }
            let found = try await read("select min(n) from (values \(rows.joined(separator: ",\n"))) v (n, is_bad) where is_bad = 1")
            if let bad = found.first?.rows.first?.first??.description, let index = Int(bad) {
                throw RowSaveError(change: checks[index].change, DatabaseError(kind: .query, message: checks[index].problem))
            }
        }
    }

    private static let checkedTypes: Set = [
        "tinyint", "smallint", "int", "bigint", "decimal", "numeric", "money", "smallmoney", "float", "real", "date", "time", "datetime",
        "smalldatetime", "datetime2", "datetimeoffset", "xml", "json", "vector",
    ]

    private static func word(_ type: String) -> String { String(type.prefix { $0.isLetter || $0.isNumber || $0 == "_" }) }

    private static let rowSyntax = RowSyntax(
        name: bracketed, rowOfDefaults: "DEFAULT VALUES", returnsRows: false,
        // Into a table, as a trigger on the one that is written allows no other OUTPUT.
        keyOutput: { key in
            let columns = key.map { "\(bracketed($0.name)) \($0.type == "rowversion" ? "binary(8)" : $0.type)" }.joined(separator: ", ")
            let written = key.map { "inserted." + bracketed($0.name) }.joined(separator: ", ")
            return ("DECLARE \(newKey) TABLE (\(columns));\n", "OUTPUT \(written) INTO \(newKey)")
        },
        lock: { "SELECT \($0) FROM \($1) WITH (UPDLOCK) WHERE \($2)" },
        literal: { text, column, _ in try literal(text, column) })

    fileprivate static let newKey = "@ttyrant_key"

    private static func literal(_ text: String, _ column: EditableRows.Column) throws -> String {
        // It would end the statement there.
        if text.utf8.contains(0) { throw RowSyntax.BadValue("text cannot hold a NUL character.") }
        let isBlank = text.allSatisfy(\.isWhitespace)
        let isBytes = text.wholeMatch(of: /0x([0-9A-Fa-f]{2})*/) != nil
        switch word(column.type) {
        case "tinyint", "smallint", "int", "bigint":
            // The server would cut a fraction off.
            guard RowSyntax.isWholeNumber(text) else { throw RowSyntax.BadValue("“\(text)” is not a whole number.") }
            guard text.count <= 38 else { throw RowSyntax.BadValue("“\(text)” is too large.") }
            return text
        case "bit":
            // Any other number would become 1.
            switch text.lowercased() {
            case "1", "true": return "1"
            case "0", "false": return "0"
            default: throw RowSyntax.BadValue("“\(text)” is not 0 or 1.")
            }
        case "decimal", "numeric", "money", "smallmoney", "float", "real":
            // In quotes, `12,50` would be 1250 as money.
            guard text.wholeMatch(of: /[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?/) != nil else {
                throw RowSyntax.BadValue("“\(text)” is not a number.")
            }
            guard text.prefix(while: { $0 != "e" && $0 != "E" }).count(where: \.isNumber) <= 38 else {
                throw RowSyntax.BadValue("“\(text)” has more than 38 digits.")
            }
        case "datetime", "smalldatetime":
            guard !isBlank else { throw RowSyntax.BadValue("write a date, or set it to NULL.") }
            // With hyphens the session's language says which is the day; without them nothing does.
            if let parts = text.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[ T](.*))?/), text.utf8.allSatisfy({ $0 < 128 }) {
                let time = parts.4.map(String.init) ?? ""
                // Only the form with a T takes a zone, and its day is plain as well.
                if time.hasSuffix("Z") { return SQLServerDriver.quoted("\(parts.1)-\(parts.2)-\(parts.3)T\(time)") }
                return SQLServerDriver.quoted("\(parts.1)\(parts.2)\(parts.3)\(time.isEmpty ? "" : " " + time)")
            }
            // As it was typed: `Feb 1 2026`.
            return SQLServerDriver.quoted(text, prefix: "N")
        case "xml":
            // The text goes as UTF-16, and the server refuses one that says it is something else. It does not keep this line.
            var text = text
            if let declaration = text.prefixMatch(of: /<\?xml[^>]*?(\s+encoding\s*=\s*(?:"[^"]*"|'[^']*'))/) {
                text.removeSubrange(declaration.1.startIndex..<declaration.1.endIndex)
            }
            return SQLServerDriver.quoted(text, prefix: "N")
        case "date", "time", "datetime2", "datetimeoffset":
            // It would be 1900-01-01, or midnight.
            guard !isBlank else { throw RowSyntax.BadValue("write a date or a time, or set it to NULL.") }
        case "uniqueidentifier":
            // Whatever comes after it would be left out.
            guard text.wholeMatch(of: /\{?[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}?/) != nil, text.hasPrefix("{") == text.hasSuffix("}") else {
                throw RowSyntax.BadValue("“\(text)” is not a uniqueidentifier.")
            }
        case "binary", "varbinary", "image", "rowversion":
            guard isBytes else { throw RowSyntax.BadValue("write the bytes in hexadecimal, such as 0x1F.") }
            return text
        case "geometry", "geography", "hierarchyid", "udt":
            // As the grid shows it. Their own text, such as POINT (1 2), is taken as well.
            return isBytes ? text : SQLServerDriver.quoted(text, prefix: "N")
        default: break
        }
        return SQLServerDriver().literal(text, type: column.type)
    }

    // MARK: Saving

    /// An error can end the whole transaction in SQL Server, and no savepoint keeps it from that. What the user has done in it is
    /// worth more than rows that are read again.
    func runAgain(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
        guard await !isInTransaction() else {
            throw DatabaseError(kind: .query, message: "If the query failed, SQL Server could roll the transaction back. Run it to see the rows.")
        }
        return try await run(sql, rowLimit: rowLimit)
    }

    func save(_ script: RowScript) async throws -> SavedRows {
        do {
            return try await inOneRun { stop in
                guard self.whereNamesLand == script.rows.session else {
                    throw DatabaseError(kind: .query, message: "The session's database or user has changed since the query ran. Run it again.")
                }
                return try Writer(connection: self, stop: stop).save(script)
            }
        } catch let error as DatabaseError {
            throw RowSaveError(error)
        }
    }

    /// On the connection's queue, in `inOneRun`.
    private final class Writer: RowWriter {
        let connection: SQLServerConnection
        let stop: StopRequest
        /// Whether the transaction is the user's to end, but was begun here: with IMPLICIT_TRANSACTIONS on, and none open yet.
        private var beganTheirs = false

        init(connection: SQLServerConnection, stop: StopRequest) {
            self.connection = connection
            self.stop = stop
        }

        /// With IMPLICIT_TRANSACTIONS on, one BEGIN counts as two.
        func begin() throws -> Bool {
            let kind = try connection.runUnstopped(
                """
                if @@trancount > 0 begin save transaction ttyrant_rows; select 'theirs' end
                else if @@options & 2 = 2 begin begin transaction; while @@trancount > 1 commit transaction; select 'begun' end
                else begin begin transaction; select 'ours' end
                """, stop
            ).last?.first ?? nil
            guard let kind else { throw DatabaseError(kind: .query, message: "The server began no transaction. Nothing was saved.") }
            beganTheirs = kind == "begun"
            return kind == "ours"
        }

        func read(_ sql: String) throws -> [[String?]] { try connection.runForRows(sql).last?.rows ?? [] }

        func write(_ statement: RowScript.Statement, in rows: EditableRows) throws -> [String?]? {
            let givesKey = statement.sql.hasPrefix("DECLARE \(SQLServerConnection.newKey) ")
            // A trigger can give results of its own before these. Its rows are not in the count, nor its number in SCOPE_IDENTITY.
            let results = try connection.runForRows(
                statement.sql + ";\nselect @@rowcount ttyrant_rows, scope_identity() ttyrant_identity"
                    + (givesKey ? ";\nselect * from \(SQLServerConnection.newKey)" : "")
            ).suffix(givesKey ? 2 : 1)
            guard let told = results.first, told.columns.first?.name == "ttyrant_rows", let row = told.rows.first, let count = row[0].flatMap(Int.init) else {
                throw DatabaseError(kind: .query, message: "The server did not say how many rows it changed. Nothing was saved.")
            }
            if count == 0, statement.sql.hasPrefix("DELETE") { throw NoRowDeleted() }
            guard count == 1 else {
                throw DatabaseError(kind: .query, message: "The server changed \(count) rows, not one. Nothing was saved.")
            }
            if statement.sql.hasPrefix("DELETE") { return nil }
            if givesKey { return results.last.flatMap { $0.rows.count == 1 ? $0.rows[0] : nil } }
            return try key(statement, in: rows, number: row[1])
        }

        /// The key as the server has it, which may be written differently.
        private func key(_ statement: RowScript.Statement, in rows: EditableRows, number: String?) throws -> [String?]? {
            let columns = rows.key.compactMap { rows.columns[$0] }
            let values = zip(columns, statement.key).compactMap { column, value in value ?? (column.isNumbered ? number : nil) }
            guard columns.count == rows.key.count, values.count == columns.count else { return nil }
            let names = columns.map { SQLServerConnection.bracketed($0.name) }
            let found = try read(
                """
                SELECT \(names.joined(separator: ", ")) FROM \(SQLServerConnection.qualified(rows.table.schema, rows.table.name))
                WHERE \(zip(names, values).map { "\($0) = \($1)" }.joined(separator: " AND "))
                """)
            return found.count == 1 ? found[0] : nil
        }

        func commit() throws { _ = try connection.runUnstopped("commit transaction", stop) }

        /// SQL Server has nothing that lets go of a savepoint.
        func keep() throws {
            guard try connection.runUnstopped("select xact_state()", stop).last == ["1"] else {
                throw DatabaseError(kind: .query, message: "The transaction has ended. Nothing was saved.")
            }
        }

        /// Some errors end the whole transaction, and it is then gone by now.
        func undo(isOurs: Bool) -> Bool {
            if isOurs || beganTheirs {
                return (try? connection.runUnstopped("if @@trancount > 0 rollback transaction", stop)) != nil
            }
            return (try? connection.runUnstopped(
                "if xact_state() = 1 begin rollback transaction ttyrant_rows; select 'back' end", stop).last == ["back"]) == true
        }

        func checkCanceled() throws { try connection.checkCanceled() }
    }
}
