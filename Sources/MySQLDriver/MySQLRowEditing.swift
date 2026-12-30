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
        let (created, about, charsets) = try await reading {
            (
                try self.records("SHOW CREATE TABLE \(place)").first?["CREATE TABLE"],
                try self.records(
                    """
                    SELECT t.TABLE_TYPE, t.ENGINE, e.TRANSACTIONS FROM information_schema.TABLES t
                    LEFT JOIN information_schema.ENGINES e ON e.ENGINE = t.ENGINE
                    WHERE t.TABLE_SCHEMA = \(Self.literal(first.schema)) AND t.TABLE_NAME = \(Self.literal(first.table))
                    """).first,
                try self.readCharsets()
            )
        }
        guard let created else { return .readOnly("“\(name)” is a view") }
        // The catalog does not list it, and may have another table of its name.
        if created.uppercased().hasPrefix("CREATE TEMPORARY") { return .readOnly("“\(name)” is a temporary table") }
        guard about?["TABLE_TYPE"] == "BASE TABLE" else { return .readOnly("“\(name)” is not a table") }
        guard about?["TRANSACTIONS"] == "YES" else {
            return .readOnly("“\(name)” is a \(about?["ENGINE"] ?? "") table, which cannot undo a change that fails")
        }
        guard charsets.allSatisfy({ $0 == "utf8mb4" }) else {
            return .readOnly("the session's character set is not utf8mb4")
        }
        let table = CatalogObject(kind: .table, schema: first.schema, name: first.table)
        return EditableRows.editability(
            of: table, try await describe(table), names: source.columns.map { $0?.name },
            isExact: { !$0.hasPrefix("float") && !$0.hasPrefix("double") })
    }

    func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript {
        try await onQueue {
            let session = try self.readSession()
            let dialect = Self.dialect(of: try self.open())
            return try Self.rowSyntax(dialect).script(for: changes, in: rows, session: session)
        }
    }

    func save(_ script: RowScript) async throws -> SavedRows {
        try await withTaskCancellationHandler {
            try await onQueue {
                do {
                    try self.checkMayRun()
                    guard try self.readSession() == script.session else {
                        throw DatabaseError(kind: .query, message: "The session has changed. Review the changes again.")
                    }
                } catch let error as DatabaseError {
                    throw RowSaveError(error)
                }
                let mysql = try self.open()
                return try self.inOneRun { try Writer(connection: self, mysql: mysql).save(script) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func readCharsets() throws -> [String?] {
        try runBlocking(
            "SELECT @@character_set_client, @@character_set_connection, @@character_set_results", rowLimit: 1
        ).first?.rows.first ?? []
    }

    /// What decides how a string in a statement is read.
    private func readSession() throws -> [String] {
        let charsets = try readCharsets().map { $0 ?? "" }
        return charsets + [String(Self.dialect(of: try open()).stringsUseBackslashEscapes)]
    }

    private static func rowSyntax(_ dialect: SQLDialect) -> RowSyntax {
        RowSyntax(
            dialect: dialect, rowOfDefaults: "() VALUES ()", returnsKeys: false,
            lock: { "SELECT \($0) FROM \($1) WHERE \($2) FOR UPDATE" },
            literal: { text, column in
                let quoted = dialect.stringsUseBackslashEscapes ? string(text) : "'" + text.escaping(["'": "''"]) + "'"
                switch column.type.lowercased().prefix(while: \.isLetter) {
                case "tinyint", "smallint", "mediumint", "int", "bigint", "year":
                    // The server would round a fraction, in quotes too.
                    guard RowSyntax.isWholeNumber(text) else { throw RowSyntax.BadValue("“\(text)” is not a whole number.") }
                    return text
                case "decimal", "float", "double":
                    return RowSyntax.isNumber(text) ? text : quoted
                case "bit":
                    // In quotes it would be the bits of the characters.
                    if RowSyntax.isWholeNumber(text), !text.hasPrefix("-") { return text }
                    fallthrough
                case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob", "geometry", "vector":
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
        private static let changedValue: Set = ["1048", "1264", "1265", "1292", "1364", "1366", "1406"]

        func begin() throws -> Bool {
            let status = mysql.pointee.server_status
            // Without autocommit, the user ends every transaction, one not yet begun too.
            let isUsers = status & UInt32(SERVER_STATUS_IN_TRANS) != 0 || status & UInt32(SERVER_STATUS_AUTOCOMMIT) == 0
            try connection.execute(isUsers ? "SAVEPOINT ttyrant_rows" : "START TRANSACTION", mysql)
            return !isUsers
        }

        func read(_ sql: String) throws -> [[String?]] {
            try connection.send(sql, mysql, rowLimit: .max).first?.rows ?? []
        }

        func write(_ statement: RowScript.Statement, in rows: EditableRows) throws -> [String?]? {
            let count = try connection.send(statement.sql, mysql, rowLimit: .max).last?.rowsAffected ?? 0
            let number = mysql_insert_id(mysql)
            let warnings = mysql_warning_count(mysql)
            // An update that leaves the row as it was counts none; that there
            // is one row was seen when it was locked.
            let isUpdate = statement.sql.hasPrefix("UPDATE")
            guard count == 1 || (isUpdate && count == 0) else {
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

        func commit() throws { try connection.withoutStopping { try connection.execute("COMMIT", mysql) } }
        func keep() throws { try connection.withoutStopping { try connection.execute("RELEASE SAVEPOINT ttyrant_rows", mysql) } }

        func undo(isOurs: Bool) -> Bool {
            (try? connection.withoutStopping {
                // After a deadlock the server has ended the transaction, and has no such savepoint.
                try connection.execute(isOurs ? "ROLLBACK" : "ROLLBACK TO SAVEPOINT ttyrant_rows", mysql)
                if !isOurs { try connection.execute("RELEASE SAVEPOINT ttyrant_rows", mysql) }
            }) != nil
        }

        func checkCanceled() throws { try connection.checkCanceled() }
    }
}
