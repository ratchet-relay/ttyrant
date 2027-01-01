import DatabaseDriver
import Foundation

// MARK: - Around exported rows

extension SQLServerConnection {
    /// The indexes, checks, foreign keys and triggers after the rows, which come in any order and are not to be changed.
    func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows {
        let parts = try await parts(of: table)
        let writer = SQLServerTableWriter(parts)
        if writer.isExternal { throw DatabaseError(kind: .query, message: "\(parts.name) is an external table: its rows are somewhere else.") }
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

    /// Has the foreign keys that the rows could not go in with off until all are there: a key to the table itself, as a row can refer to
    /// a later one, and one whose rows were never checked, as they can refer to nothing.
    ///
    /// What is done is up to the table the rows go to, when the file runs. A key that is off there stays off, one the server trusts is
    /// checked again, and one with rows that refer to nothing is only off where the server does not trust it there either. A login that may
    /// not alter the table still gets the rows in, if the keys let it.
    ///
    /// A key to the table itself that the server does not trust would take anything when it is on again. So the rows that refer to nothing are
    /// counted before and after, and more of them are refused, unless the key of that name is not trusted where the rows are from either. To
    /// have the server check the key before the rows is no way: where that fails, it ends the transaction.
    ///
    /// All of it is one transaction, so that a load that fails leaves the keys as they were. `sqlcmd` goes on after an error, and what comes
    /// then must not be loaded alone: the list of keys is gone with the transaction, and without it nothing runs. A memory-optimized table
    /// cannot be altered in a transaction. It goes without, and a list that is left of a load that failed is used by the next one.
    /// A file that stops at a syntax error leaves its transaction open. The next one in the session knows it by a table made in it.
    func scriptAroundRows(of table: CatalogObject, into target: String) async throws -> TableScriptAroundRows {
        let parts = try await parts(of: table)
        let sight = try await sight(of: parts)
        let writer = SQLServerTableWriter(parts)
        var script = try writer.aroundRows()
        script.before = Self.variableNote(([target] + parts.ownColumns.compactMap { $0["name"] }).joined(separator: "\n"))
            + (sight.notes + writer.periodNotes).map { "-- \($0)\n" }.joined()
        func text(_ value: String) -> String { SQLServerDriver.quoted(value, prefix: "N") }
        func isOwn(_ key: Record) -> Bool { key["schema_name"] == parts.schema && key["table_name"] == parts.name }
        func names(_ keys: [Record]) -> String { keys.compactMap { $0["name"] }.map(text).joined(separator: ", ") }
        let unchecked = parts.foreignKeys.filter { $0["is_disabled"] != "1" && $0["is_not_trusted"] == "1" }
        let others = unchecked.filter { !isOwn($0) }
        // One that is not for replication is never trusted, and says nothing of its rows by that.
        let exempt = unchecked.filter { isOwn($0) && $0["is_not_for_replication"] != "1" }
        guard !others.isEmpty || parts.foreignKeys.contains(where: isOwn) else { return script }
        let (list, load, object) = ("#ttyrant_keys", "#ttyrant_load", "OBJECT_ID(\(text(target)))")
        func isThere(_ table: String) -> String { "OBJECT_ID(N'tempdb..\(table)')" }
        let isOther = others.isEmpty ? "" : " OR (k.is_not_trusted = 1 AND k.name IN (\(names(others))))"
        let isCounted = "k.is_not_trusted = 1 AND k.referenced_object_id = k.parent_object_id" + (exempt.isEmpty ? "" : " AND k.name NOT IN (\(names(exempt)))")
        func alter(_ words: String) -> String { "\(text("ALTER TABLE \(target) ")) + \(words) + N' CONSTRAINT ' + QUOTENAME(name) + N';'" }
        /// Something for each column of a key, one after the other.
        func each(_ sql: String) -> String {
            """
            (SELECT \(sql) FROM sys.foreign_key_columns c
                    JOIN sys.columns f ON f.object_id = c.parent_object_id AND f.column_id = c.parent_column_id
                    JOIN sys.columns t ON t.object_id = c.referenced_object_id AND t.column_id = c.referenced_column_id
                    WHERE c.constraint_object_id = k.object_id FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)')
            """
        }
        if !unchecked.isEmpty {
            script.before += "-- Rows can refer to nothing by \(unchecked.compactMap { $0["name"] }.joined(separator: ", ").split(whereSeparator: \.isNewline).joined(separator: " ")): the server does not trust it where they are from.\n"
        }
        script.batchStart = "IF \(isThere(list)) IS NULL SET NOEXEC ON;\n"
        // The second time, the count has the first one taken from it.
        script.before += """
            -- All rows are loaded, or none. Foreign keys that could be in the way are off until the end.
            IF @@TRANCOUNT > 0 AND \(isThere(load)) IS NOT NULL ROLLBACK TRANSACTION;
            SET XACT_ABORT ON;
            IF ISNULL(OBJECTPROPERTY(\(object), 'TableIsMemoryOptimized'), 0) = 0
            BEGIN
                BEGIN TRANSACTION;
                IF \(isThere(load)) IS NULL CREATE TABLE \(load) (id int);
            END;
            IF \(isThere(list)) IS NULL
                CREATE TABLE \(list) (parent int, name sysname COLLATE DATABASE_DEFAULT, is_not_trusted bit, lost bigint, counting nvarchar(max) COLLATE DATABASE_DEFAULT);
            INSERT INTO \(list) SELECT k.parent_object_id, k.name, k.is_not_trusted, 0, CASE WHEN \(isCounted) THEN
                N'UPDATE \(list) SET lost = (SELECT COUNT_BIG(*) FROM ' + \(text(target)) + N' f WHERE NOT EXISTS (SELECT * FROM ' + \(text(target)) + N' t WHERE 1 = 1'
                + \(each("N' AND t.' + QUOTENAME(t.name) + N' = f.' + QUOTENAME(f.name)"))
                + N')' + \(each("N' AND f.' + QUOTENAME(f.name) + N' IS NOT NULL'"))
                + N') - lost WHERE parent = ' + CONVERT(nvarchar(20), k.parent_object_id) + N' AND name = N' + QUOTENAME(k.name, N'''') + N';' END
            FROM sys.foreign_keys k
            WHERE k.parent_object_id = \(object) AND k.is_disabled = 0 AND HAS_PERMS_BY_NAME(\(text(target)), 'OBJECT', 'ALTER') = 1
                AND (k.referenced_object_id = k.parent_object_id\(isOther))
                AND (HAS_PERMS_BY_NAME(\(text(target)), 'OBJECT', 'SELECT') = 1 OR NOT (\(isCounted)));
            GO
            \(script.batchStart)DECLARE @off nvarchar(max) = N'';
            UPDATE \(list) SET lost = 0;
            SELECT @off += ISNULL(counting, N'') + \(alter("N'NOCHECK'")) FROM \(list) WHERE parent = \(object);
            EXEC (@off);
            GO
            \(script.batchStart)
            """
        script.after = """
            GO

            \(script.batchStart)DECLARE @count nvarchar(max) = N'', @on nvarchar(max) = N'', @unchecked nvarchar(max) = N'';
            SELECT @count += ISNULL(counting, N''), @on += \(alter("CASE is_not_trusted WHEN 1 THEN N'WITH NOCHECK CHECK' ELSE N'WITH CHECK CHECK' END")),
                @unchecked += \(alter("N'WITH NOCHECK CHECK'")) FROM \(list) WHERE parent = \(object);
            BEGIN TRY
                EXEC (@count);
                IF EXISTS (SELECT * FROM \(list) WHERE parent = \(object) AND lost > 0)
                    THROW 50000, N'Rows of this file refer to rows that are not there, by a foreign key of the table to itself.', 1;
                EXEC (@on);
            END TRY
            BEGIN CATCH
                IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
                ELSE BEGIN EXEC (@unchecked); DROP TABLE \(list); END;
                THROW;
            END CATCH;
            DROP TABLE \(list);
            IF \(isThere(load)) IS NOT NULL DROP TABLE \(load);
            IF @@TRANCOUNT > 0 COMMIT TRANSACTION;
            SET XACT_ABORT OFF;
            GO
            SET NOEXEC OFF;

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
                select convert(nvarchar(40), i.last_value), convert(nvarchar(40), i.increment_value), convert(nvarchar(9), i.system_type_id),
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
        // Of an object and a column there is that right since SQL Server 2022. An older one says NULL.
        let results = try await read(
            """
            select c.name from sys.masked_columns c where c.object_id = object_id(\(name)) and c.is_masked = 1
              and isnull(has_perms_by_name(null, 'DATABASE', 'UNMASK'), 0) = 0 and isnull(has_perms_by_name(\(name), 'OBJECT', 'UNMASK'), 0) = 0
              and isnull(has_perms_by_name(\(name), 'OBJECT', 'UNMASK', quotename(c.name), 'COLUMN'), 0) = 0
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
                let last = "(SELECT CONVERT(decimal(38, 0), last_value) FROM sys.identity_columns WHERE object_id = OBJECT_ID(\(SQLServerDriver.quoted(original, prefix: "N"))))"
                script.add(String(Self.counting(
                    on: name, from: last, by: increment, in: Self.range(type: identity?["system_type_id"], precision: identity?["precision"])).dropLast()))
            }
        }
        script.endBatch()
        if let period {
            let name = Self.qualified(parts.schema, copy.name)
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
