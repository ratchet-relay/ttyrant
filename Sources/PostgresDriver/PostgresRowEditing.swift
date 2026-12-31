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
        // Here and below: one that is stopped is not to fail the transaction the user has open.
        let (relation, names) = try await reading {
            try self.withFullNames(find: {}) {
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
        }
        guard let relation, let schema = relation[0], let name = relation[1] else { return .readOnly("the table is no longer there") }
        guard ["r", "p"].contains(relation[2]) else {
            let kinds = ["v": "a view", "m": "a materialized view", "f": "a foreign table"]
            return .readOnly("“\(name)” is \(relation[2].flatMap { kinds[$0] } ?? "not a table")")
        }
        guard relation[3] == "t" || !PostgresDriver().isSystemSchema(schema) else {
            return .readOnly("“\(name)” is the server's own table")
        }
        let (reading, encoding) = try await onQueue { (self.howValuesAreRead, self.howTextIsRead.last) }
        guard encoding == "UTF8" else { return .readOnly("the session's client_encoding is not UTF8") }
        // By a later statement of the same script.
        guard reading == source.session else {
            return .readOnly("the session's settings have changed since the query ran")
        }
        let table = CatalogObject(kind: .table, schema: schema, name: name)
        let columns = Dictionary(names.map { ($0[0] ?? "", $0[1]) }, uniquingKeysWith: { first, _ in first })
        let editability = EditableRows.editability(
            of: table, try await describe(table), names: source.columns.map { $0.flatMap { columns[$0.name] ?? nil } },
            keyProblem: Self.keyProblem)
        guard case .editable(var rows) = editability else { return editability }
        rows.session = reading
        let money = try await moneyColumns(of: oid)
        for place in rows.columns.indices {
            guard let column = rows.columns[place], let isPlain = money[column.name] else { continue }
            rows.columns[place]?.isMoney = isPlain
            if !isPlain {
                rows.columns[place]?.readOnlyReason = "“\(column.name)” holds several amounts of money, which are read by a setting of the server's"
            }
        }
        let operators = try await keyOperators(of: oid)
        for place in rows.key {
            guard let column = rows.columns[place], let found = operators[column.name] else {
                return .readOnly("the key of “\(name)” has a type that cannot be compared")
            }
            if let problem = Self.keyProblem(found.type) { return .readOnly("the key of “\(name)” \(problem)") }
            // Written out only where the server might not find them.
            if !found.isBuiltIn || found.isDomain { rows.columns[place]?.cast = found.type }
            rows.columns[place]?.isDomain = found.isDomain
            if found.schema != "pg_catalog" {
                rows.columns[place]?.equals = "OPERATOR(\(SQLDialect.postgres.identifier(found.schema)).\(found.name))"
            }
        }
        return .editable(rows)
    }

    /// The columns of `money`, or of a domain over it, and whether each holds
    /// one amount and not an array of them.
    private func moneyColumns(of oid: String) async throws -> [String: Bool] {
        let found = try await reading {
            try self.withFullNames(find: {}) {
                try self.rows(
                    """
                    with recursive base(name, type, is_plain) as (
                      select attname, atttypid, true from pg_catalog.pg_attribute
                      where attrelid = \(oid) and attnum > 0 and not attisdropped
                      union all
                      select b.name, case t.typtype when 'd' then t.typbasetype else t.typelem end, b.is_plain and t.typtype = 'd'
                      from base b join pg_catalog.pg_type t on t.oid = b.type
                      where t.typtype = 'd' or t.typcategory = 'A' and t.typelem <> 0
                    )
                    select name, is_plain from base where type = 'pg_catalog.money'::regtype
                    """)
            }
        }
        return Dictionary(found.map { ($0[0] ?? "", $0[1] == "t") }, uniquingKeysWith: { first, _ in first })
    }

    private static func keyProblem(_ type: String) -> String? {
        if ["real", "double precision"].contains(type) { return "has a type whose values are rounded" }
        // Which the server does not report.
        if type == "money" { return "has a type that is read by the session's settings" }
        // What a name stands for goes by the search path, and the row found by
        // it would print as the one that was meant.
        if type.wholeMatch(of: /reg[a-z]+(\[\])*/) != nil { return "is a name that depends on the search path" }
        return nil
    }

    /// How the values of a key are compared.
    private struct KeyOperator {
        var schema: String
        var name: String
        /// The column's type, or what a domain is made of, with its schema.
        var type: String
        var isBuiltIn: Bool
        var isDomain: Bool
    }

    /// For each column in a unique index, the operator that index says two
    /// values are equal by.
    private func keyOperators(of oid: String) async throws -> [String: KeyOperator] {
        let found = try await reading {
            try self.withFullNames(find: {}) {
                try self.rows(
                    """
                    with recursive base(number, type, modifier) as (
                      select attnum, atttypid, atttypmod from pg_catalog.pg_attribute
                      where attrelid = \(oid) and attnum > 0 and not attisdropped
                      union all
                      select b.number, d.typbasetype, d.typtypmod from base b
                      join pg_catalog.pg_type d on d.oid = b.type and d.typtype = 'd'
                    )
                    select a.attname, n.nspname, o.oprname, t.typnamespace = 'pg_catalog'::regnamespace,
                           pg_catalog.format_type(b.type, b.modifier), a.atttypid <> b.type
                    from pg_catalog.pg_index i
                    cross join lateral generate_series(0, i.indnatts::int - 1) place
                    join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[place]
                    join base b on b.number = a.attnum
                    join pg_catalog.pg_type t on t.oid = b.type and t.typtype <> 'd'
                    join pg_catalog.pg_opclass c on c.oid = i.indclass[place]
                    join pg_catalog.pg_am m on m.oid = c.opcmethod and m.amname = 'btree'
                    join pg_catalog.pg_amop p on p.amopfamily = c.opcfamily and p.amopstrategy = 3
                      and p.amoplefttype = c.opcintype and p.amoprighttype = c.opcintype
                    join pg_catalog.pg_operator o on o.oid = p.amopopr
                    join pg_catalog.pg_namespace n on n.oid = o.oprnamespace
                    where i.indrelid = \(oid) and i.indisunique
                    order by i.indisprimary
                    """)
            }
        }
        return Dictionary(
            found.map { row in
                (
                    row[0] ?? "",
                    KeyOperator(
                        schema: row[1] ?? "", name: row[2] ?? "=", type: row[4] ?? "", isBuiltIn: row[3] == "t", isDomain: row[5] == "t")
                )
            }, uniquingKeysWith: { $1 })
    }

    func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript {
        try await onQueue { try Self.rowSyntax.script(for: changes, in: rows, session: self.howValuesAreRead) }
    }

    func save(_ script: RowScript) async throws -> SavedRows {
        let stop = StopRequest()
        return try await withTaskCancellationHandler {
            try await onQueue {
                self.stopRequest = stop
                defer { self.stopRequest = nil }
                do {
                    try stop.check()
                    try self.checkMayRun()
                } catch let error as DatabaseError {
                    throw RowSaveError(error)
                }
                guard self.howValuesAreRead == script.rows.session else {
                    throw RowSaveError(
                        DatabaseError(kind: .query, message: "The session's settings have changed since the query ran. Run it again."))
                }
                return try self.inOneRun { try Writer(connection: self).save(script) }
            }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    private static let rowSyntax = RowSyntax(
        name: { SQLDialect.postgres.identifier($0) }, rowOfDefaults: "DEFAULT VALUES", returnsRows: true,
        lock: { "SELECT \($0) FROM \($1) WHERE \($2) FOR UPDATE" },
        literal: { text, column, _ in
            // It would end the statement there.
            if text.utf8.contains(0) { throw RowSyntax.BadValue("text cannot hold a NUL character.") }
            if column.isMoney {
                // In quotes, `12,50` would be 1250 where a comma groups digits.
                guard RowSyntax.isNumber(text) else {
                    throw RowSyntax.BadValue("write the amount as a plain number, such as 1250.50.")
                }
                return text
            }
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
                if count == 0, statement.returns != nil { throw NoRowDeleted() }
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
