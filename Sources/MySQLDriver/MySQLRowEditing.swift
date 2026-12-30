import CMariaDB
import DatabaseDriver
import Foundation

/// Changing the rows a query gave.
extension MySQLConnection {
    func editability(of result: QueryResult) async throws -> RowEditability {
        guard let source = result.source else { return .readOnly("it is not known where these rows are from") }
        let read: [String]
        do {
            read = try EditableQuery.table(in: source.sql, dialect: try await onQueue { Self.dialect(of: try self.open()) })
        } catch let refusal as EditableQuery.Refusal {
            return .readOnly(refusal.reason)
        }
        let columns = source.columns.compactMap { $0 }
        guard let first = columns.first, let name = read.last,
            columns.allSatisfy({ $0.schema == first.schema && $0.table == first.table })
        else { return .readOnly("the result shows no column of a table") }
        // Of a view, the server may give the table that is behind it.
        let current = await currentDatabase()
        let database = read.count > 1 ? read[read.count - 2] : current ?? ""
        guard name.lowercased() == first.table.lowercased(), database.lowercased() == first.schema.lowercased() else {
            return .readOnly("“\(name)” is not a table")
        }
        guard !MySQLDriver().isSystemDatabase(first.schema) else {
            return .readOnly("“\(name)” is the server's own table")
        }

        let place = Self.qualified(first.schema, first.table)
        let (created, about, session, version, server) = try await reading {
            (
                try self.records("SHOW CREATE TABLE \(place)").first?["CREATE TABLE"],
                try self.records(
                    """
                    SELECT t.TABLE_TYPE, t.ENGINE, e.TRANSACTIONS FROM information_schema.TABLES t
                    LEFT JOIN information_schema.ENGINES e ON e.ENGINE = t.ENGINE
                    WHERE t.TABLE_SCHEMA = \(Self.literal(first.schema)) AND t.TABLE_NAME = \(Self.literal(first.table))
                    """).first,
                try self.readSession(), String(self.settingsVersion),
                try self.runBlocking("SELECT @@system_time_zone, @@lower_case_table_names", rowLimit: 1).first?.rows.first ?? []
            )
        }
        guard let created else { return .readOnly("“\(name)” is a view") }
        // The catalog does not list it, and may have another table of its name.
        if created.uppercased().hasPrefix("CREATE TEMPORARY") { return .readOnly("“\(name)” is a temporary table") }
        guard about?["TABLE_TYPE"] == "BASE TABLE" else { return .readOnly("“\(name)” is not a table") }
        guard about?["TRANSACTIONS"] == "YES" else {
            return .readOnly("“\(name)” is a \(about?["ENGINE"] ?? "") table, which cannot undo a change that fails")
        }
        guard session.prefix(3).allSatisfy({ $0 == "utf8mb4" }) else {
            return .readOnly("the session's character set is not utf8mb4")
        }
        // By a later statement of the same script.
        guard source.session == [version] else {
            return .readOnly("the session's settings have changed since the query ran")
        }
        let table = CatalogObject(kind: .table, schema: first.schema, name: first.table)
        // Elsewhere an hour comes twice in autumn, and is printed the same both times.
        let zone = session.count > 3 ? session[3] : ""
        let hasEvenTime = zone.wholeMatch(of: /[+-][0-9]{2}:[0-9]{2}/) != nil || (zone == "SYSTEM" ? server.first ?? nil : zone) == "UTC"
        let editability = EditableRows.editability(
            of: table, try await describe(table), names: source.columns.map { $0?.name },
            // A foreign key has the name as it was typed.
            foldsNames: server.last != "0",
            keyProblem: { type in
                if type.hasPrefix("float") || type.hasPrefix("double") { return "has a type whose values are rounded" }
                if type.hasPrefix("timestamp"), !hasEvenTime {
                    return "has a time that can come twice when the clocks change; set the session's time_zone to '+00:00' to edit these rows"
                }
                return nil
            })
        guard case .editable(var rows) = editability else { return editability }
        rows.session = session
        return .editable(rows)
    }

    func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript {
        try await onQueue {
            let session = try self.readSession()
            let dialect = Self.dialect(of: try self.open())
            let numbersZero = !(session.last ?? "").contains("NO_AUTO_VALUE_ON_ZERO")
            return try Self.rowSyntax(dialect, numbersZero: numbersZero).script(for: changes, in: rows, session: session)
        }
    }

    func save(_ script: RowScript) async throws -> SavedRows {
        let stop = StopRequest()
        return try await withTaskCancellationHandler {
            try await onQueue {
                self.stopRequest = stop
                defer { self.stopRequest = nil }
                do {
                    try self.checkMayRun()
                    guard try self.readSession() == script.rows.session else {
                        throw DatabaseError(
                            kind: .query, message: "The session's settings have changed since the query ran. Run it again.")
                    }
                } catch let error as DatabaseError {
                    throw RowSaveError(error)
                }
                let mysql = try self.open()
                return try self.inOneRun { try Writer(connection: self, mysql: mysql).save(script) }
            }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    /// What decides how a value in a statement is read: the character sets
    /// first, and the SQL mode last.
    private func readSession() throws -> [String] {
        try runBlocking(
            "SELECT @@character_set_client, @@character_set_connection, @@character_set_results, @@time_zone, @@sql_mode", rowLimit: 1
        ).first?.rows.first?.map { $0 ?? "" } ?? []
    }

    /// The values an `enum` or a `set` is declared with.
    private static func members(of type: String) -> [String] {
        type.matches(of: /'((?:[^']|'')*)'/).map { $0.1.replacingOccurrences(of: "''", with: "'") }
    }

    /// `numbersZero`: a zero in a new row stands for the next number.
    private static func rowSyntax(_ dialect: SQLDialect, numbersZero: Bool) -> RowSyntax {
        RowSyntax(
            // Always quoted: which words are reserved grows with the version.
            name: quoted, rowOfDefaults: "() VALUES ()", returnsRows: false,
            lock: { "SELECT \($0) FROM \($1) WHERE \($2) FOR UPDATE" },
            literal: { text, column, use in
                if use == .insert, numbersZero, column.isNumbered, Double(text) == 0 {
                    throw RowSyntax.BadValue("0 would become the next number.")
                }
                let quoted = dialect.stringsUseBackslashEscapes ? string(text) : "'" + text.escaping(["'": "''"]) + "'"
                switch column.type.lowercased().prefix(while: \.isLetter) {
                case "tinyint", "smallint", "mediumint", "int", "bigint", "year":
                    // The server would round a fraction, in quotes too.
                    guard RowSyntax.isWholeNumber(text) else { throw RowSyntax.BadValue("“\(text)” is not a whole number.") }
                    return text
                case "decimal", "float", "double":
                    if RowSyntax.isNumber(text) { return text }
                    // Of `12,50` the server would take the 12, and without strict mode say so only in a note.
                    guard text.wholeMatch(of: /[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?/) != nil else {
                        throw RowSyntax.BadValue("“\(text)” is not a number.")
                    }
                    return quoted
                case "enum", "set":
                    // Digits that are no value of it are taken for a value's place, in quotes too.
                    let typed = column.type.lowercased().hasPrefix("set") ? text.split(separator: ",").map(String.init) : [text]
                    let members = members(of: column.type)
                    let isPlace = { (text: String) in RowSyntax.isWholeNumber(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    if !members.contains(text), isPlace(text) || typed.contains(where: { isPlace($0) && !members.contains($0) }) {
                        throw RowSyntax.BadValue("“\(text)” is not one of its values.")
                    }
                    return quoted
                case "bit":
                    // In quotes it would be the bits of the characters.
                    if RowSyntax.isWholeNumber(text), !text.hasPrefix("-") { return text }
                    fallthrough
                case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob", "vector", "geometry", "point", "linestring",
                    "polygon", "multipoint", "multilinestring", "multipolygon", "geomcollection", "geometrycollection":
                    guard text.hasPrefix("0x") || column.type.lowercased().hasPrefix("bit") else { return quoted }
                    guard text.wholeMatch(of: /0x([0-9A-Fa-f]{2})*/) != nil else {
                        throw RowSyntax.BadValue("“\(text)” is not a value in hexadecimal.")
                    }
                    return text == "0x" ? "''" : text
                default: return quoted
                }
            })
    }

    /// On the connection's queue, in `inOneRun`.
    private struct Writer: RowWriter {
        let connection: MySQLConnection
        let mysql: UnsafeMutablePointer<MYSQL>

        /// What the server says when, without strict mode, it writes something
        /// else than it was given: no value, one out of range, cut or not of the type.
        private static let changedValue: Set = ["1048", "1264", "1265", "1292", "1299", "1364", "1366", "1406"]

        func begin() throws -> Bool {
            let status = mysql.pointee.server_status
            // Without autocommit, the user ends every transaction, one not yet begun too.
            let isUsers = status & UInt32(SERVER_STATUS_IN_TRANS) != 0 || status & UInt32(SERVER_STATUS_AUTOCOMMIT) == 0
            // `START TRANSACTION` would let go of what the user locked with `LOCK TABLES`.
            try connection.execute(isUsers ? "SAVEPOINT ttyrant_rows" : "SET autocommit = 0", mysql)
            return !isUsers
        }

        func read(_ sql: String) throws -> [[String?]] {
            try connection.send(sql, mysql, rowLimit: .max).first?.rows ?? []
        }

        func write(_ statement: RowScript.Statement, in rows: EditableRows) throws -> [String?]? {
            let result = try connection.send(statement.sql, mysql, rowLimit: .max).last
            let count = result?.rowsAffected ?? 0
            let number = mysql_insert_id(mysql)
            let warnings = mysql_warning_count(mysql)
            // An update that leaves the row as it was counts none, as does one
            // that finds none: a delete before it can have taken the row along.
            let isUnchanged = count == 0 && statement.sql.hasPrefix("UPDATE") && Self.matched(result?.status ?? "") == 1
            if count == 0, statement.sql.hasPrefix("DELETE") { throw NoRowDeleted() }
            guard count == 1 || isUnchanged else {
                throw DatabaseError(kind: .query, message: "The server changed \(count) rows, not one. Nothing was saved.")
            }
            if warnings > 0 {
                let changed = try read("SHOW WARNINGS").first { row in
                    row.count >= 3 && row[0] != "Note" && row[1].map(Self.changedValue.contains) == true
                }
                if let changed {
                    throw DatabaseError(
                        kind: .query, message: "\(changed[2] ?? "The value does not fit"). Nothing was saved.", code: changed[1])
                }
            }
            if statement.sql.hasPrefix("DELETE") { return nil }
            return try key(statement, in: rows, number: number)
        }

        /// The first number of `(Rows matched: 1  Changed: 0  Warnings: 0)`,
        /// whose words are in the server's language.
        private static func matched(_ status: String) -> Int? {
            status.firstMatch(of: /\([^0-9]*([0-9]+)/).flatMap { Int($0.1) }
        }

        /// The key as the server has it, which may be written differently.
        private func key(_ statement: RowScript.Statement, in rows: EditableRows, number: UInt64) throws -> [String?]? {
            let columns = rows.key.compactMap { rows.columns[$0] }
            let values = zip(columns, statement.key).map { column, value in
                value ?? (column.isNumbered && number > 0 ? String(number) : nil)
            }
            guard columns.count == rows.key.count, !values.contains(nil) else { return nil }
            let names = columns.map { MySQLConnection.quoted($0.name) }
            let condition = zip(names, values).map { "\($0) = \($1 ?? "NULL")" }.joined(separator: " AND ")
            let found = try read(
                "SELECT \(names.joined(separator: ", ")) FROM \(MySQLConnection.qualified(rows.table.schema, rows.table.name)) WHERE \(condition)")
            return found.count == 1 ? found[0] : nil
        }

        func commit() throws {
            try connection.withoutStopping {
                try connection.execute("COMMIT", mysql)
                // It is saved by now: this fails only with the connection.
                try? connection.execute("SET autocommit = 1", mysql)
            }
        }
        func keep() throws { try connection.withoutStopping { try connection.execute("RELEASE SAVEPOINT ttyrant_rows", mysql) } }

        func undo(isOurs: Bool) -> Bool {
            (try? connection.withoutStopping {
                // After a deadlock the server has ended the transaction, and has no such savepoint.
                try connection.execute(isOurs ? "ROLLBACK" : "ROLLBACK TO SAVEPOINT ttyrant_rows", mysql)
                // Not when that failed: turning it on would commit.
                try connection.execute(isOurs ? "SET autocommit = 1" : "RELEASE SAVEPOINT ttyrant_rows", mysql)
            }) != nil
        }

        func checkCanceled() throws { try connection.checkCanceled() }
    }
}
