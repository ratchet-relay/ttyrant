import DatabaseDriver
import Foundation

// MARK: - Around exported rows

extension SQLServerConnection {
    /// The indexes, checks, foreign keys and triggers after the rows, which come in any order and are not to be changed.
    func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows {
        let parts = try await parts(of: table)
        let writer = SQLServerTableWriter(parts)
        if writer.isExternal { throw DatabaseError(kind: .query, message: "\(parts.name) is an external table: its rows are somewhere else.") }
        if let column = writer.columnsOfHiddenExpressions.first {
            throw DatabaseError(
                kind: .query, message: "\(column) is computed, and this login may not see how: the new table would have no values in it. Export the data only, or with a login that has VIEW DEFINITION on the table.")
        }
        let sight = try await sight(of: parts)
        var script = try writer.aroundRows()
        var before = SQLServerScript()
        for note in sight.notes + writer.periodNotes { before.add(note: note) }
        writer.addTable(to: &before, guards: true)
        writer.addIndexesBeforeRows(to: &before)
        var after = SQLServerScript()
        writer.addRest(to: &after, isAfterRows: true)
        script.before = before.text + "GO\n"
        script.after = after.batches.isEmpty ? "" : "GO\n\n" + after.text
        script.before = Self.variableNote(script.before + script.after) + script.before
        return script
    }

    /// `sqlcmd` puts something else in the place of its variables, also in names and strings. A value is written so that it finds none in it,
    /// which a name or an expression cannot be.
    private static func variableNote(_ text: String) -> String {
        text.contains("$(") ? "-- Load this file with sqlcmd -x. Without that, sqlcmd changes names or expressions in it that look like its variables.\n" : ""
    }

    /// A row can refer to a later one by a key to the table itself, and the server checks that key at the end of each statement. So the rows
    /// go to a temporary table first, and from there all at once. Then no key has to be switched off, which would take the right to alter the
    /// table, lock it for everybody and need a transaction. The server refuses what it would refuse from anybody, and then takes none of them.
    ///
    /// `sqlcmd` goes on after an error, and other clients do within a batch too. With an INSERT of rows missing, none are to be loaded. Each one
    /// is looked at, as `@@ERROR` is of the last statement alone.
    /// It also runs nothing more at all where an INSERT of several rows fails and its batch goes on. So the INSERT is the last in its own, or
    /// what fails is caught, for the session to take identities of other tables again.
    func scriptAroundRows(of table: CatalogObject, into target: String) async throws -> TableScriptAroundRows {
        let parts = try await parts(of: table)
        let sight = try await sight(of: parts)
        let writer = SQLServerTableWriter(parts)
        var script = try writer.aroundRows()
        script.before = Self.variableNote(([target] + parts.ownColumns.compactMap { $0["name"] }).joined(separator: "\n"))
            + (sight.notes + writer.periodNotes).map { "-- \($0)\n" }.joined()
        guard parts.foreignKeys.contains(where: { $0["schema_name"] == parts.schema && $0["table_name"] == parts.name }) else { return script }
        let (rows, columns) = ("#ttyrant_rows", writer.columnsToCopy.joined(separator: ", "))
        let identity = parts.ownColumns.first { $0["seed"] != nil }?["name"].flatMap { SQLServerDriver().givingIdentities(to: target, columns: [$0]) }
        var insert = "INSERT INTO \(target) (\(columns))\nSELECT \(columns) FROM \(rows);"
        if let identity { insert = "BEGIN TRY\n\(identity.before)\n\(insert)\n\(identity.after)\nEND TRY\nBEGIN CATCH\n\(identity.after)\nTHROW;\nEND CATCH;" }
        script.rowsTable = rows
        script.insertGuard = "IF @@ERROR <> 0 SET NOEXEC ON;\n"
        script.before += """
            -- Rows can refer to later ones, so they are put together here first and go to the table all at once.
            IF OBJECT_ID(N'tempdb..\(rows)') IS NOT NULL DROP TABLE \(rows);
            GO
            CREATE TABLE \(rows) (
                \(writer.columnsOfRows.joined(separator: ",\n    "))
            );
            GO
            \(script.insertGuard)
            """
        script.after = """
            GO

            \(script.insertGuard)\(insert)
            GO
            SET NOEXEC OFF;
            GO
            IF OBJECT_ID(N'tempdb..\(rows)') IS NOT NULL DROP TABLE \(rows);

            """
        return script
    }

    /// Without this the next row would be numbered after the last one there is, though later ones were deleted. Ends what `addTable` began
    /// to guard.
    func counters(of table: CatalogObject) async throws -> String {
        let end = "GO\n\nSET NOEXEC OFF;\n"
        let name = Self.qualified(table.schema, table.name)
        let last = try await read(
            Self.finding(table) + """
                select convert(nvarchar(40), \(Self.lastNumber(of: name))), convert(nvarchar(40), i.increment_value), convert(nvarchar(9), i.system_type_id),
                       convert(nvarchar(9), i.precision), convert(nvarchar(1), t.is_memory_optimized), i.name
                from sys.identity_columns i join sys.tables t on t.object_id = i.object_id where i.object_id = @id
                """
        ).first?.rows.first
        guard let last, let value = last[0], let increment = last[1] else { return end }
        guard last[4] == "1" else {
            return "GO\n\n" + Self.counting(on: name, from: value, by: increment, in: Self.range(type: last[2], precision: last[3])) + "\n" + end
        }
        // The server cannot set the number of such a table.
        let edge = increment.hasPrefix("-") ? "min" : "max"
        let there = try await read(
            "select case when \(edge)(convert(decimal(38, 0), \(Self.bracketed(last[5] ?? "")))) = \(value) then 1 else 0 end from \(name) with (snapshot)").first?.rows.first?[0]
        guard there != "1" else { return end }
        return "GO\n\n-- The last number the original gave out is \(value), of a row that is gone. The server cannot set that for a memory-optimized table: "
            + "this one goes on after its last row.\n" + end
    }

    /// SQL for the last number a table's identity gave out, NULL if the first is to come. A table without rows can have been told where to
    /// begin: the server then has no last number, but the next one.
    private static func lastNumber(of table: String) -> String {
        let name = SQLServerDriver.quoted(table, prefix: "N")
        return """
            (SELECT COALESCE(CONVERT(decimal(38, 0), last_value), CASE WHEN IDENT_CURRENT(\(name)) <> CONVERT(decimal(38, 0), seed_value)
                THEN IDENT_CURRENT(\(name)) - CONVERT(decimal(38, 0), increment_value) END)
            FROM sys.identity_columns WHERE object_id = OBJECT_ID(\(name)))
            """
    }

    /// The least and the most a whole number of a type can be. The numbers of `sys.types.system_type_id`.
    private static func range(type: String?, precision: String?) -> (least: String, most: String) {
        switch type {
        case "48": return ("0", "255")
        case "52": return ("-32768", "32767")
        case "56": return ("-2147483648", "2147483647")
        case "127": return ("-9223372036854775808", "9223372036854775807")
        default:
            let most = String(repeating: "9", count: precision.flatMap(Int.init) ?? 38)
            return ("-" + most, most)
        }
    }

    /// A table that never had a row takes the number itself for its first one, and any other goes on after it. Mostly the rows have
    /// brought it there already, and not every login that can load them may set it. After the last number of the type there is none, and
    /// an empty table then begins with that one.
    private static func counting(on table: String, from value: String, by increment: String, in range: (least: String, most: String)) -> String {
        let name = SQLServerDriver.quoted(table, prefix: "N")
        let hasNext = increment.hasPrefix("-") ? "@last >= \(range.least) - (\(increment))" : "@last <= \(range.most) - \(increment)"
        return """
            DECLARE @last decimal(38, 0) = \(value);
            DECLARE @now decimal(38, 0) = (SELECT CONVERT(decimal(38, 0), last_value) FROM sys.identity_columns WHERE object_id = OBJECT_ID(\(name)));
            IF @now IS NULL AND \(hasNext) SET @last += \(increment);
            IF @last <> @now OR (@now IS NULL AND @last IS NOT NULL) DBCC CHECKIDENT (\(name), RESEED, @last) WITH NO_INFOMSGS;
            """
    }

    /// What of a table's rows this login gets.
    struct Sight {
        /// The columns it gets with a mask in the place of the value.
        var masked: [String]
        /// Whether a security policy leaves out rows. The server says so only to a login that may see the policy.
        var isFiltered: Bool
        /// Whether one does anything at all to the table, such as refuse changes.
        var hasPolicy: Bool

        var notes: [String] {
            var notes = masked.map { "The values of \($0) are masked: this login may not see them." }
            if isFiltered { notes.append("A security policy filters this table. Rows can be missing.") }
            return notes.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        }
    }

    private func sight(of parts: Parts) async throws -> Sight {
        let name = SQLServerDriver.quoted(Self.qualified(parts.schema, parts.name), prefix: "N")
        // Of a column there is that right since SQL Server 2022, with what is granted and denied above it. An older one says NULL.
        let results = try await read(
            """
            select c.name from sys.masked_columns c where c.object_id = object_id(\(name)) and c.is_masked = 1
              and coalesce(has_perms_by_name(\(name), 'OBJECT', 'UNMASK', quotename(c.name), 'COLUMN'), has_perms_by_name(null, 'DATABASE', 'UNMASK'), 0) = 0
            order by c.column_id;
            select count(case when p.predicate_type_desc = 'FILTER' then 1 end), count(*) from sys.security_predicates p join sys.security_policies s on s.object_id = p.object_id
            where p.target_object_id = object_id(\(name)) and s.is_enabled = 1;
            """)
        guard results.count == 2 else { throw Self.unreadable }
        let predicates = results[1].rows.first
        return Sight(masked: results[0].rows.compactMap { $0[0] }, isFiltered: predicates?[0] != "0", hasPolicy: predicates?[1] != "0")
    }
}

extension SQLServerTableWriter {
    /// What to know of the rows, without a script yet. Throws where an INSERT could not bring them back.
    fileprivate func aroundRows() throws -> TableScriptAroundRows {
        if isEdge {
            throw DatabaseError(kind: .query, message: "\(parts.name) is an edge table: its rows refer to rows by numbers that those only have here.")
        }
        if let column = parts.ownColumns.first(where: { $0["encryption_type"] != nil }), let name = column["name"] {
            throw DatabaseError(kind: .query, message: "\(name) is encrypted by its clients, and the server takes no such value from a script.")
        }
        return TableScriptAroundRows(
            before: "", omitted: Set(parts.ownColumns.filter { $0["is_column_set"] == "1" }.compactMap { $0["name"] }),
            // An export reads in a transaction, and there such a table wants to be told how.
            hint: isInMemory ? " WITH (SNAPSHOT)" : "")
    }
}

extension SQLServerTableWriter {
    /// The server takes no value for a period's times.
    fileprivate var periodNotes: [String] {
        guard parts.table["period_start"] != nil else { return [] }
        return ["The times of its period are those of when this runs" + (parts.table["temporal_type"] == "2" ? ", and the rows of its history are not in here." : ".")]
    }
}

// MARK: - Duplicating a table

extension SQLServerConnection {
    /// All in one transaction, which ends with the first error. The server has names of constraints and triggers only once in a schema, so
    /// the copy's get others. It is not versioned: a history belongs to one table. Its rows keep the times of their period, which the server
    /// takes only before the columns are a period.
    func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
        var parts = try await parts(of: table)
        let original = Self.qualified(parts.schema, parts.name)
        func refusal(_ reason: String) -> DatabaseError { DatabaseError(kind: .query, message: "\(table.name) cannot be duplicated here: \(reason)") }
        guard parts.table["is_external"] != "1" else { throw refusal("it is an external table.") }
        guard parts.table["is_memory_optimized"] != "1" else { throw refusal("SQL Server makes no memory-optimized table in a transaction.") }
        let sight = try await sight(of: parts)
        if sight.hasPolicy { throw refusal("a security policy protects it, and the copy would have none.") }
        if copy.includesRows {
            if let column = sight.masked.first { throw refusal("this login may not see the values of \(column), and the copy would have masks for them.") }
        }

        let names = try await read("select o.name from sys.objects o where o.schema_id = schema_id(\(SQLServerDriver.quoted(parts.schema, prefix: "N")))")
        var taken = Set((names.first?.rows ?? []).compactMap { $0[0]?.lowercased() })
        taken.insert(copy.name.lowercased())
        // A key is an index too, and a table has the name of each only once.
        taken.formUnion(parts.indexes.filter { $0["constraint_name"] == nil }.compactMap { $0["name"]?.lowercased() })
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
        let text = SQLServerTriggerText(
            schema: parts.schema, table: parts.name, database: await currentDatabase(), columns: parts.columns.compactMap { $0["name"] },
            isCaseSensitive: ["_CS", "_BIN"].contains { parts.about["collation"]?.uppercased().contains($0) == true })
        for index in parts.triggers.indices {
            guard let definition = parts.triggers[index]["definition"] else { continue }
            guard let own = text.renamed(definition, to: copy.name, quotesNames: parts.triggers[index]["uses_quoted_identifier"] != "0") else {
                throw refusal("its trigger \(parts.triggers[index]["name"] ?? "") has the table's name where it can mean something else, and the copy's could change the original. Duplicate it without triggers.")
            }
            parts.triggers[index]["definition"] = own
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
        let period = copy.includesRows ? parts.takePeriod() : nil

        let writer = SQLServerTableWriter(parts)
        if let missing = writer.leftOut(withCompression: false).first { throw refusal(missing) }
        var script = SQLServerScript()
        script.add("SET XACT_ABORT ON")
        script.add("BEGIN TRANSACTION")
        script.endBatch()
        writer.addTable(to: &script)
        if copy.includesRows {
            writer.addIndexesBeforeRows(to: &script)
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
                script.add(String(Self.counting(
                    on: name, from: Self.lastNumber(of: original), by: increment, in: Self.range(type: identity?["system_type_id"], precision: identity?["precision"])).dropLast()))
            }
        }
        script.endBatch()
        if let period {
            let name = Self.qualified(parts.schema, copy.name)
            // The server rounds the start of a period, so that of a row just changed can be up to half a second ahead, which it refuses here.
            if parts.columns.contains(where: { $0["name"] == period.start && $0["scale"] != "7" }) { script.add("WAITFOR DELAY '00:00:01'") }
            script.add("ALTER TABLE \(name) ADD PERIOD FOR SYSTEM_TIME (\(Self.bracketed(period.start)), \(Self.bracketed(period.end)))")
            for column in period.hidden { script.add("ALTER TABLE \(name) ALTER COLUMN \(Self.bracketed(column)) ADD HIDDEN") }
            script.endBatch()
        }
        writer.addRest(to: &script, isAfterRows: copy.includesRows)
        script.endBatch()
        script.add("COMMIT TRANSACTION")
        return TableDuplicateScript(create: script.text)
    }
}

extension SQLServerConnection.Parts {
    /// Makes the columns of its period plain ones, and gives what it takes to have it again.
    fileprivate mutating func takePeriod() -> (start: String, end: String, hidden: [String])? {
        guard let start = table["period_start"], let end = table["period_end"] else { return nil }
        (table["period_start"], table["period_end"]) = (nil, nil)
        var hidden: [String] = []
        for index in columns.indices where ["1", "2"].contains(columns[index]["generated_always_type"]) {
            columns[index]["generated_always_type"] = "0"
            if columns[index]["is_hidden"] == "1", let name = columns[index]["name"] { hidden.append(name) }
        }
        return (start, end, hidden)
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
        // As it is, the server gives no more than 4,000 characters. Through `varchar` it gives all, in the code page of the database.
        let whole = """
            case when \(base) not in ('char', 'varchar') or datalength(\(column)) <= 4000 then \(text)
            when collationproperty(\(property("Collation")), 'CodePage') = collationproperty(convert(nvarchar(128), databasepropertyex(db_name(), 'Collation')), 'CodePage')
              then convert(nvarchar(max), convert(varchar(8000), \(column)))
            else convert(nvarchar(max), convert(int, N'a sql_variant of over 4,000 characters, in a code page that is not the database''s: ' + \(property("Collation")))) end
            """
        // As `quoted` does. By its code alone: in other collations a quote with an accent after it is not one, and one of full width is.
        let escaped = "replace(replace(replace(replace((\(whole)) collate Latin1_General_BIN2, N'''', N''''''), N'\\' + nchar(10), N'\\\\' + nchar(10) + nchar(10)), "
            + "N'\\' + nchar(13), N'\\\\' + nchar(10) + nchar(13)), N'$(', N'$\\' + nchar(10) + N'(')"
        let length = "convert(int, sql_variant_property(\(column), 'MaxLength'))"
        func size(_ bytes: String) -> String { "N'(' + convert(nvarchar(10), isnull(nullif(\(bytes), 0), 1)) + N')'" }
        return """
            N'CAST(CAST(' + case
            when \(base) in ('char', 'varchar', 'nchar', 'nvarchar') then N'N''' + \(escaped) + N''' COLLATE ' + \(property("Collation"))
            when \(base) in ('binary', 'varbinary') then convert(nvarchar(max), convert(varbinary(8000), \(column)), 1)
            when \(base) in ('float', 'real') then convert(nvarchar(50), convert(float, \(column)), 3)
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
