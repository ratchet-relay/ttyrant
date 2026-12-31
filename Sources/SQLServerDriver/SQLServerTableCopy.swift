import DatabaseDriver
import Foundation

// MARK: - Around exported rows

extension SQLServerConnection {
    /// The indexes, checks, foreign keys and triggers after the rows, which come in any order and are not to be changed.
    func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows {
        let parts = try await parts(of: table)
        let writer = SQLServerTableWriter(parts)
        let sight = try await sight(of: parts)
        var script = try writer.aroundRows(sight)
        var before = SQLServerScript()
        for note in sight.notes { before.add(note: note) }
        if parts.table["temporal_type"] == "2" {
            before.add(note: "The times of its period are those of when this runs, and the rows of its history are not in here.")
        }
        writer.addTable(to: &before)
        var after = SQLServerScript()
        writer.addRest(to: &after)
        script.before = before.text + "GO\n"
        script.after = after.batches.isEmpty ? "" : "GO\n\n" + after.text
        return script
    }

    /// Has the foreign keys that are on not checked until all rows are there: one can refer to a later one. Then they are on again,
    /// and all rows are checked for those that the server trusted.
    func scriptAroundRows(of table: CatalogObject, into target: String) async throws -> TableScriptAroundRows {
        let parts = try await parts(of: table)
        let sight = try await sight(of: parts)
        var script = try SQLServerTableWriter(parts).aroundRows(sight)
        script.before = sight.notes.map { "-- \($0)\n" }.joined()
        let keys = parts.foreignKeys.filter { $0["is_disabled"] != "1" }
        guard !keys.isEmpty else { return script }
        // The table the rows go to can have others, or none.
        func alter(_ key: Record, _ words: String) -> String {
            let (name, text) = (key["name"] ?? "", { SQLServerDriver.quoted($0, prefix: "N") })
            return "IF EXISTS (SELECT * FROM sys.foreign_keys WHERE parent_object_id = OBJECT_ID(\(text(target))) AND name = \(text(name)))\n"
                + "    ALTER TABLE \(target) \(words) CONSTRAINT \(Self.bracketed(name));\n"
        }
        script.before += "-- Foreign keys are off until the end of this file. If it stops before that, they stay off.\n"
            + keys.map { alter($0, "NOCHECK") }.joined() + "GO\n"
        script.after = "GO\n\n" + keys.map { alter($0, "WITH \($0["is_not_trusted"] == "1" ? "NOCHECK" : "CHECK") CHECK") }.joined()
        return script
    }

    /// Without this the next row would be numbered after the last one there is, though later ones were deleted.
    func counters(of table: CatalogObject) async throws -> String {
        let last = try await read(
            Self.finding(table) + """
                select convert(nvarchar(40), i.last_value), convert(nvarchar(40), i.increment_value) from sys.identity_columns i
                join sys.tables t on t.object_id = i.object_id where i.object_id = @id and t.is_memory_optimized = 0
                """
        ).first?.rows.first
        guard let last, let value = last[0], let increment = last[1] else { return "" }
        return "GO\n\n" + Self.counting(on: Self.qualified(table.schema, table.name), from: value, by: increment) + "\n"
    }

    /// A table that never had a row takes the number itself for its first one, and any other goes on after it.
    private static func counting(on table: String, from value: String, by increment: String) -> String {
        let name = SQLServerDriver.quoted(table, prefix: "N")
        return """
            DECLARE @last decimal(38, 0) = \(value);
            IF EXISTS (SELECT * FROM sys.identity_columns WHERE object_id = OBJECT_ID(\(name)) AND last_value IS NULL) SET @last += \(increment);
            IF @last IS NOT NULL DBCC CHECKIDENT (\(name), RESEED, @last) WITH NO_INFOMSGS;
            """
    }

    /// What of a table's rows this login gets.
    struct Sight {
        /// The columns it gets with a mask in the place of the value.
        var masked: [String]
        /// Whether a security policy leaves out rows. The server says so only to a login that may see the policy.
        var isFiltered: Bool

        var notes: [String] {
            var notes = masked.map { "The values of \($0) are masked: this login may not see them." }
            if isFiltered { notes.append("A security policy filters this table. Rows can be missing.") }
            return notes.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        }
    }

    private func sight(of parts: Parts) async throws -> Sight {
        let name = SQLServerDriver.quoted(Self.qualified(parts.schema, parts.name), prefix: "N")
        // Of an object and a column there is that right since SQL Server 2022. An older one says NULL.
        let results = try await read(
            """
            select c.name from sys.masked_columns c where c.object_id = object_id(\(name)) and c.is_masked = 1
              and isnull(has_perms_by_name(null, 'DATABASE', 'UNMASK'), 0) = 0 and isnull(has_perms_by_name(\(name), 'OBJECT', 'UNMASK'), 0) = 0
              and isnull(has_perms_by_name(\(name), 'OBJECT', 'UNMASK', quotename(c.name), 'COLUMN'), 0) = 0
            order by c.column_id;
            select count(*) from sys.security_predicates p join sys.security_policies s on s.object_id = p.object_id
            where p.target_object_id = object_id(\(name)) and p.predicate_type_desc = 'FILTER' and s.is_enabled = 1;
            """)
        guard results.count == 2 else { throw Self.unreadable }
        return Sight(masked: results[0].rows.compactMap { $0[0] }, isFiltered: results[1].rows.first?[0] != "0")
    }
}

extension SQLServerTableWriter {
    /// What to know of the rows, without a script yet. Throws where an INSERT could not bring them back.
    fileprivate func aroundRows(_ sight: SQLServerConnection.Sight) throws -> TableScriptAroundRows {
        if isExternal { throw DatabaseError(kind: .query, message: "\(parts.name) is an external table: its rows are somewhere else.") }
        if isEdge {
            throw DatabaseError(kind: .query, message: "\(parts.name) is an edge table: its rows refer to rows by numbers that those only have here.")
        }
        if let column = parts.ownColumns.first(where: { $0["encryption_key"] != nil }), let name = column["name"] {
            throw DatabaseError(kind: .query, message: "\(name) is encrypted by its clients, and the server takes no such value from a script.")
        }
        return TableScriptAroundRows(
            before: "", omitted: Set(parts.ownColumns.filter { $0["is_column_set"] == "1" }.compactMap { $0["name"] }),
            // An export reads in a transaction, and there such a table wants to be told how.
            hint: isInMemory ? " WITH (SNAPSHOT)" : "")
    }
}

// MARK: - Duplicating a table

extension SQLServerConnection {
    /// All in one transaction, which ends with the first error. The server has names of constraints and triggers only once in a schema, so
    /// the copy's get others. It is not versioned: a history belongs to one table.
    func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
        var parts = try await parts(of: table)
        let original = Self.qualified(parts.schema, parts.name)
        func refusal(_ reason: String) -> DatabaseError { DatabaseError(kind: .query, message: "\(table.name) cannot be duplicated here: \(reason)") }
        guard parts.table["is_external"] != "1" else { throw refusal("it is an external table.") }
        guard parts.table["is_memory_optimized"] != "1" else { throw refusal("SQL Server makes no memory-optimized table in a transaction.") }
        if copy.includesRows {
            let sight = try await sight(of: parts)
            if let column = sight.masked.first { throw refusal("this login may not see the values of \(column), and the copy would have masks for them.") }
            if sight.isFiltered { throw refusal("a security policy filters its rows, and the copy could go without some.") }
        }

        let names = try await read("select o.name from sys.objects o where o.schema_id = schema_id(\(SQLServerDriver.quoted(parts.schema, prefix: "N")))")
        var taken = Set((names.first?.rows ?? []).compactMap { $0[0]?.lowercased() })
        taken.insert(copy.name.lowercased())
        func rename(_ records: inout [Record], _ key: String) {
            for index in records.indices {
                guard let old = records[index][key] else { continue }
                let new = TableDuplicate.freeName(for: old) { taken.contains($0.lowercased()) }
                taken.insert(new.lowercased())
                records[index][key] = new
            }
        }
        if !copy.parts.contains(.foreignKeys) { parts.foreignKeys = [] }
        if !copy.parts.contains(.triggers) { parts.triggers = [] }
        for index in parts.foreignKeys.indices where parts.foreignKeys[index]["schema_name"] == parts.schema && parts.foreignKeys[index]["table_name"] == parts.name {
            parts.foreignKeys[index]["table_name"] = copy.name
        }
        rename(&parts.indexes, "constraint_name")
        // The index of a key is called what the key is.
        for index in parts.indexes.indices { parts.indexes[index]["constraint_name"].map { parts.indexes[index]["name"] = $0 } }
        rename(&parts.columns, "default_name")
        rename(&parts.checks, "name")
        rename(&parts.foreignKeys, "name")
        rename(&parts.triggers, "name")
        parts.table["temporal_type"] = "0"
        parts.about["name"] = copy.name

        let writer = SQLServerTableWriter(parts)
        if let missing = writer.leftOut(withCompression: false).first { throw refusal(missing) }
        var script = SQLServerScript()
        script.add("SET XACT_ABORT ON")
        script.add("BEGIN TRANSACTION")
        script.endBatch()
        writer.addTable(to: &script)
        if copy.includesRows {
            script.endBatch()
            let columns = writer.columnsToCopy
            guard !columns.isEmpty else { throw refusal("it has no column that takes a value.") }
            let (name, list) = (Self.qualified(parts.schema, copy.name), columns.joined(separator: ", "))
            let identity = parts.columns.first { $0["seed"] != nil }
            if identity != nil { script.add("SET IDENTITY_INSERT \(name) ON") }
            script.add("INSERT INTO \(name) WITH (TABLOCK) (\(list))\nSELECT \(list) FROM \(original)")
            if let increment = identity?["increment"] {
                script.add("SET IDENTITY_INSERT \(name) OFF")
                // Now, as rows can have come since the original was looked at.
                let last = "(SELECT CONVERT(decimal(38, 0), last_value) FROM sys.identity_columns WHERE object_id = OBJECT_ID(\(SQLServerDriver.quoted(original, prefix: "N"))))"
                script.add(String(Self.counting(on: name, from: last, by: increment).dropLast()))
            }
        }
        script.endBatch()
        writer.addRest(to: &script)
        script.endBatch()
        script.add("COMMIT TRANSACTION")
        return TableDuplicateScript(create: script.text)
    }
}

// MARK: - Values without a type of their own

extension SQLServerDriver {
    /// A `sql_variant` comes without the type it is of, so the server writes it. Each is cast to it again: in an INSERT of several rows
    /// a number beside a date would be one too.
    public func writtenValue(of column: String, type: String) -> String? {
        guard type.lowercased() == "sql_variant" else { return nil }
        func property(_ name: String) -> String { "convert(nvarchar(128), sql_variant_property(\(column), '\(name)'))" }
        let (base, text) = (property("BaseType"), "convert(nvarchar(max), \(column))")
        // As `quoted` does.
        let escaped = "replace(replace(replace(\(text), N'''', N''''''), N'\\' + nchar(10), N'\\\\' + nchar(10) + nchar(10)), "
            + "N'\\' + nchar(13), N'\\\\' + nchar(10) + nchar(13))"
        let length = "convert(int, sql_variant_property(\(column), 'MaxLength'))"
        func size(_ bytes: String) -> String { "N'(' + convert(nvarchar(10), isnull(nullif(\(bytes), 0), 1)) + N')'" }
        return """
            N'CAST(CAST(' + case
            when \(base) in ('char', 'varchar', 'nchar', 'nvarchar') then N'N''' + \(escaped) + N''' COLLATE ' + \(property("Collation"))
            when \(base) in ('binary', 'varbinary') then convert(nvarchar(max), convert(varbinary(8000), \(column)), 1)
            when \(base) in ('float', 'real') then convert(nvarchar(max), convert(float, \(column)), 3)
            when \(base) in ('money', 'smallmoney') then convert(nvarchar(max), convert(money, \(column)), 2)
            when \(base) = 'uniqueidentifier' then N'''' + \(text) + N''''
            when \(base) like '%date%' or \(base) = 'time' then N'''' + convert(nvarchar(max), \(column), 126) + N''''
            else \(text) end + N' AS ' + \(base) + case
            when \(base) in ('char', 'varchar', 'binary', 'varbinary') then \(size(length))
            when \(base) in ('nchar', 'nvarchar') then \(size(length + " / 2"))
            when \(base) in ('decimal', 'numeric') then N'(' + \(property("Precision")) + N',' + \(property("Scale")) + N')'
            when \(base) in ('time', 'datetime2', 'datetimeoffset') then N'(' + \(property("Scale")) + N')'
            else N'' end + N') AS sql_variant)'
            """
    }
}
