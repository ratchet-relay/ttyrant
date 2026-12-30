import CLibPQ
import DatabaseDriver
import Foundation

/// Changing the rows a query gave.
extension PostgresConnection {
    func editability(of result: QueryResult) async throws -> RowEditability {
        guard let source = result.source else { return .readOnly("it is not known where these rows are from") }
        do {
            _ = try EditableQuery.table(in: source.sql, dialect: try await onQueue { self.sessionDialect })
        } catch let refusal as EditableQuery.Refusal {
            return .readOnly(refusal.reason)
        }
        // The one table the query reads: a function's or a subquery's columns have none.
        let oids = Set(source.columns.compactMap { $0?.table })
        guard let oid = oids.first, oids.count == 1, UInt32(oid) != nil else {
            return .readOnly("the result shows no column of a table")
        }
        let (relation, names) = try await reading {
            (
                try self.rows(
                    """
                    select n.nspname, c.relname, c.relkind::text, c.relpersistence::text from pg_catalog.pg_class c
                    join pg_catalog.pg_namespace n on n.oid = c.relnamespace where c.oid = \(oid)
                    """).first,
                try self.rows(
                    "select attnum, attname from pg_catalog.pg_attribute where attrelid = \(oid) and attnum > 0 and not attisdropped")
            )
        }
        guard let relation, let schema = relation[0], let name = relation[1] else { return .readOnly("the table is no longer there") }
        guard ["r", "p"].contains(relation[2]) else {
            let kinds = ["v": "a view", "m": "a materialized view", "f": "a foreign table"]
            return .readOnly("“\(name)” is \(relation[2].flatMap { kinds[$0] } ?? "not a table")")
        }
        guard relation[3] == "t" || !PostgresDriver().isSystemSchema(schema) else {
            return .readOnly("“\(name)” is the server's own table")
        }
        if try await onQueue({ self.howTextIsRead.last != "UTF8" }) {
            return .readOnly("the session's client_encoding is not UTF8")
        }
        let table = CatalogObject(kind: .table, schema: schema, name: name)
        let columns = Dictionary(names.map { ($0[0] ?? "", $0[1]) }, uniquingKeysWith: { first, _ in first })
        return EditableRows.editability(
            of: table, try await describe(table), names: source.columns.map { $0.flatMap { columns[$0.name] ?? nil } },
            isExact: { !["real", "double precision"].contains($0) })
    }

    func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript {
        try await onQueue { try Self.rowSyntax.script(for: changes, in: rows, session: self.howTextIsRead) }
    }

    func save(_ script: RowScript) async throws -> SavedRows {
        try await withTaskCancellationHandler {
            try await onQueue {
                do { try self.checkMayRun() } catch let error as DatabaseError { throw RowSaveError(error) }
                guard self.howTextIsRead == script.session else {
                    throw RowSaveError(DatabaseError(kind: .query, message: "The session has changed. Review the changes again."))
                }
                return try self.inOneRun { try Writer(connection: self).save(script) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private static let rowSyntax = RowSyntax(
        dialect: .postgres, rowOfDefaults: "DEFAULT VALUES", returnsKeys: true,
        lock: { "SELECT \($0) FROM \($1) WHERE \($2) FOR UPDATE" },
        literal: { text, column in
            // It would end the statement there.
            if text.utf8.contains(0) { throw RowSyntax.BadValue("text cannot hold a NUL character.") }
            switch column.type.prefix(while: { $0 != "(" && $0 != "[" }) {
            // A fraction without quotes would be rounded; in them the server refuses it.
            case "smallint" where !column.type.hasSuffix("]"), "integer" where !column.type.hasSuffix("]"),
                "bigint" where !column.type.hasSuffix("]"):
                if RowSyntax.isWholeNumber(text), !text.hasPrefix("+") { return text }
            case "numeric" where !column.type.hasSuffix("]"):
                if RowSyntax.isNumber(text) { return text }
            case "boolean" where !column.type.hasSuffix("]"):
                if text == "t" { return "true" }
                if text == "f" { return "false" }
            default: break
            }
            return commentLiteral(text)
        })

    /// On the connection's queue, in `inOneRun`.
    private struct Writer: RowWriter {
        let connection: PostgresConnection

        private func command(_ sql: String) throws {
            _ = try connection.runBlocking(sql, rowLimit: 0, isCancelable: false)
        }

        func begin() throws -> Bool {
            switch connection.transactionStatus {
            case PQTRANS_INERROR:
                throw DatabaseError(kind: .query, message: "The open transaction has failed. Roll it back first.")
            case PQTRANS_INTRANS:
                try command("savepoint ttyrant_rows")
                return false
            default:
                try command("begin")
                return true
            }
        }

        func read(_ sql: String) throws -> [[String?]] { try connection.rows(sql) }

        func write(_ statement: RowScript.Statement, in rows: EditableRows) throws -> [String?]? {
            let result = try connection.runBlocking(statement.sql, rowLimit: .max).last
            guard let count = result?.rowsAffected, count == 1 else {
                let count = result?.rowsAffected ?? 0
                throw DatabaseError(kind: .query, message: "The server changed \(count) rows, not one. Nothing was saved.")
            }
            return result?.rows.first
        }

        /// In a transaction that has failed, `commit` rolls back and is no error.
        func commit() throws { try command("commit") }
        func keep() throws { try command("release savepoint ttyrant_rows") }

        func undo(isOurs: Bool) -> Bool {
            if isOurs, connection.transactionStatus == PQTRANS_IDLE { return true }
            return
                (try? command(
                    isOurs ? "rollback" : "rollback to savepoint ttyrant_rows; release savepoint ttyrant_rows")) != nil
        }

        func checkCanceled() throws { try connection.checkCanceled() }
    }
}
