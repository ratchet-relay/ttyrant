import DatabaseDriver
import Foundation

/// Table sizes and query plans, on a connection held to looking.
extension PostgresConnection {
    /// Nothing is set for the session: behind a pooler such as PgBouncer it
    /// may be another client's next. Each transaction sets its own limits.
    func restrict(to limits: ReadLimits) async throws {
        try await onQueue { self.limits = limits }
    }

    /// What follows a `begin` to keep its transaction within the limits, and
    /// to put the schema chosen in front of the search path.
    var limitSettings: String {
        guard let limits else { return "" }
        let first = lookingSchemas.map { "pg_catalog.quote_ident(\(Self.literal($0)))" }.joined(separator: ", ")
        let path =
            first.isEmpty
            ? ""
            : """
            ; select pg_catalog.set_config('search_path', pg_catalog.concat_ws(', ', \(first),
                nullif(pg_catalog.current_setting('search_path'), '')), true)
            """
        return "; " + Self.timeSettings(limits) + path
    }

    private static func timeSettings(_ limits: ReadLimits) -> String {
        "set local statement_timeout = '\(limits.seconds)s'; set local lock_timeout = '\(limits.lockSeconds)s'"
    }

    /// Sets the time limits anew, as a function that parsing ran can have
    /// changed them.
    private func limitTime() throws {
        if let limits { _ = try runBlocking(Self.timeSettings(limits), rowLimit: 0) }
    }

    /// `run` and its like are not for a connection held to looking.
    func checkMayRun() throws {
        guard limits != nil else { return }
        throw Self.ownError("This connection only reads table sizes and plans.")
    }

    private func checkIsRestricted() throws {
        guard limits == nil else { return }
        throw Self.ownError("Table sizes and plans are read on a connection of their own.")
    }

    private static func ownError(_ message: String) -> DatabaseError {
        var error = DatabaseError(kind: .query, message: message)
        error.isMessageFreeOfValues = true
        return error
    }

    /// Says which limit it was that ended a statement, if one did.
    static func explain(_ limits: ReadLimits, in error: inout DatabaseError) {
        func time(_ seconds: Int) -> String { "\(seconds) \(seconds == 1 ? "second" : "seconds")" }
        switch error.code {
        case "57014": error.message = "It was stopped after \(time(limits.seconds))."
        case "55P03": error.message = "The table is locked. It was given up after \(time(limits.lockSeconds))."
        default: return
        }
        error.isMessageFreeOfValues = true
    }

    // MARK: Statistics

    func statistics(of table: CatalogObject) async throws -> TableStatistics {
        try await reading {
            try self.checkIsRestricted()
            return try self.withFullNames(find: { try self.relation(table) }) { try self.statistics(ofRelation: $0) }
        }
    }

    /// The rows are counted as the planner does it: those per page when the
    /// table was last analyzed, times the pages it has now. That count is -1,
    /// or 0 pages before version 14, where it never was. An empty file has no rows.
    private func statistics(ofRelation oid: String) throws -> TableStatistics {
        let found = try rows(
            """
            with recursive tree(oid) as (
                select \(oid)::oid
                union all
                select i.inhrelid from tree join pg_inherits i on i.inhparent = tree.oid
                    join pg_class c on c.oid = i.inhrelid where c.relispartition
            ), part as (
                select c.relkind, c.reltuples::float8 as tuples, c.relpages,
                       case when c.relkind in ('r', 'm') then pg_relation_size(c.oid) end as size,
                       case when c.relkind in ('r', 'm') then pg_total_relation_size(c.oid) end as total
                from tree join pg_class c on c.oid = tree.oid where c.relkind <> 'p'
            ), counted as (
                select total, case when relkind in ('r', 'm') and size = 0 then 0
                                   when tuples < 0 then null
                                   when relkind = 'f' then nullif(tuples, 0)
                                   when relpages > 0
                                       then tuples / relpages * (size / current_setting('block_size')::float8)
                              end as count
                from part
            )
            select case when count(*) = count(count) then round(coalesce(sum(count), 0))::bigint end,
                   case when count(*) = count(total) then coalesce(sum(total), 0)::bigint end
            from counted
            """)
        let row = found.first ?? []
        return TableStatistics(
            rowCount: row.first.flatMap { $0 }.flatMap(Int.init), bytes: row.last.flatMap { $0 }.flatMap(Int.init))
    }

    // MARK: The list of tables

    /// The sizes of a table wait for whoever has it locked, or is waiting to,
    /// and one table would then keep the whole list from being read. So one
    /// locked that way is not measured. Its rows are those last counted.
    func tables(inSchema schema: String?) async throws -> TableList {
        let schema = schema.map(Self.literal) ?? "pg_catalog.current_schema()"
        return try await reading {
            try self.checkIsRestricted()
            let found = try self.withFullNames(find: { try self.rows("select \(schema)").first?.first ?? nil }) { name in
                try self.rows(Self.listOfTables(inSchema: name.map(Self.literal) ?? "null"))
            }
            return TableList(
                columns: [
                    .init("Type"), .init("Rows", .estimate), .init("Total size", .bytes), .init("Table size", .bytes),
                    .init("Index size", .bytes), .init("Owner"), .init("Partition of"), .init("Comment"),
                ],
                rows: found.compactMap { row in
                    guard let schema = row[0], let name = row[1] else { return nil }
                    let kind: CatalogObject.Kind = row[2] == "foreign" ? .foreignTable : .table
                    return .init(table: CatalogObject(kind: kind, schema: schema, name: name), values: Array(row[2...]))
                })
        }
    }

    /// Rows are counted as in `statistics(ofRelation:)`. A partitioned table
    /// has the sum of its partitions, and no sum when one is not known.
    private static func listOfTables(inSchema schema: String) -> String {
        """
        with recursive listed as (
            select c.oid, c.relname, c.relkind, c.relowner, c.relispartition, n.nspname
            from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = \(schema) and c.relkind in ('r', 'p', 'f')
        ), tree(root, oid) as (
            select oid, oid from listed
            union all
            select tree.root, i.inhrelid from tree join pg_inherits i on i.inhparent = tree.oid
                join pg_class c on c.oid = i.inhrelid where c.relispartition
        ), locked as (
            select l.relation as oid from pg_locks l
            where l.locktype = 'relation' and l.mode = 'AccessExclusiveLock' and l.relation is not null
                and l.database = (select oid from pg_database where datname = current_database())
        ), closed as (
            select oid from locked
            union select i.indrelid from pg_index i join locked on locked.oid = i.indexrelid
            union select c.oid from pg_class c join locked on locked.oid = c.reltoastrelid
            union select c.oid from pg_class c join pg_index i on i.indrelid = c.reltoastrelid
                join locked on locked.oid = i.indexrelid
        ), part as (
            select c.oid, c.relkind, c.reltuples::float8 as tuples, c.relpages,
                   case when c.relkind = 'r' and closed.oid is null then pg_relation_size(c.oid) end as size,
                   case when c.relkind = 'r' and closed.oid is null then pg_table_size(c.oid) end as data,
                   case when c.relkind = 'r' and closed.oid is null then pg_indexes_size(c.oid) end as indexes
            from (select distinct oid from tree) t join pg_class c on c.oid = t.oid
                left join closed on closed.oid = c.oid
            where c.relkind <> 'p'
        ), counted as (
            select oid, data, indexes,
                   case when size = 0 then 0
                        when tuples < 0 then null
                        when relkind = 'f' then nullif(tuples, 0)
                        when relpages > 0
                            then case when size is null then tuples
                                      else tuples / relpages * (size / current_setting('block_size')::float8) end
                   end as count
            from part
        ), summed as (
            select tree.root,
                   case when count(c.oid) = count(c.count) then round(coalesce(sum(c.count), 0))::bigint end as count,
                   case when count(c.oid) = count(c.data) then coalesce(sum(c.data), 0)::bigint end as data,
                   case when count(c.oid) = count(c.indexes) then coalesce(sum(c.indexes), 0)::bigint end as indexes
            from tree left join counted c on c.oid = tree.oid
            group by tree.root
        )
        select l.nspname, l.relname,
               case l.relkind when 'p' then 'partitioned' when 'f' then 'foreign' else 'normal' end,
               s.count, s.data + s.indexes, s.data, s.indexes, pg_get_userbyid(l.relowner),
               case when l.relispartition then (
                   select case when n.nspname = l.nspname then p.relname::text else n.nspname || '.' || p.relname end
                   from pg_inherits i join pg_class p on p.oid = i.inhparent join pg_namespace n on n.oid = p.relnamespace
                   where i.inhrelid = l.oid
               ) end,
               obj_description(l.oid, 'pg_class')
        from listed l join summed s on s.root = l.oid
        order by l.relname
        """
    }

    // MARK: Plans

    func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan {
        try await reading {
            try self.checkIsRestricted()
            return try self.planBlocking(sql)
        }
    }

    /// The server first parses the statement alone. That takes one only, so
    /// what follows `EXPLAIN` after that is one too. It keeps no name: a
    /// pooler may rename a statement, or give the next message to another
    /// server connection.
    private func planBlocking(_ sql: String) throws -> QueryPlan {
        _ = try runBlocking("begin read only" + limitSettings, rowLimit: 1, isCancelable: false)
        defer { _ = try? runBlocking("rollback", rowLimit: 0, isCancelable: false) }
        let reading = howTextIsRead
        do {
            _ = try runBlocking(sql, rowLimit: 0, parsesOnly: true)
        } catch var error as DatabaseError where error.kind == .query && !error.isMessageFreeOfValues {
            PostgresPlan.describe(&error, in: sql)
            throw error
        }
        let parameters = try parameterCountOfParsed()
        // Parsing can run a function, and that can change how a string is
        // read: what was one statement could be several now.
        guard howTextIsRead == reading else { throw Self.ownError("This statement changes settings, and is not planned.") }

        try limitTime()
        let text: String?
        var isMadeForNulls = false
        do {
            if parameters == 0 {
                text = try rows("explain (format json, verbose) \(sql)").first?.first ?? nil
            } else if serverVersion >= 160000 {
                text = try rows("explain (generic_plan, format json, verbose) \(sql)").first?.first ?? nil
            } else {
                text = try explainForAnyValue(sql, parameters)
                isMadeForNulls = true
            }
        } catch let error as DatabaseError where error.code == "42601" && error.position != nil {
            // It has been parsed, so this is of `EXPLAIN`: it takes no such statement.
            throw Self.ownError("Only a statement that reads or changes rows has a plan.")
        }
        // That plan's transaction is over, and what is asked now keeps to the limits too.
        if isMadeForNulls { _ = try runBlocking("begin read only" + limitSettings, rowLimit: 1, isCancelable: false) }
        var server = whatPlansLeaveOut
        server.parameters = parameters
        var steps = try PostgresPlan.steps(fromJSON: text ?? "", asking: server)
        steps = try PostgresPlan.leavingOutCollations(steps, in: sql, areTables: areTables)
        steps = try PostgresPlan.leavingOutRenamed(steps, in: sql, definitions: definitions)
        guard !steps.isEmpty else { throw Self.ownError("Only a statement that reads or changes rows has a plan.") }
        return QueryPlan(steps: steps, dependsOnValues: isMadeForNulls && PostgresPlan.leavesPartitionsOut(steps))
    }

    /// Whether no view and no function in SQL has one of the names, in any
    /// schema: the server may put what those say in their place. Not so without an answer.
    private func areTables(_ names: Set<String>) throws -> Bool {
        let list = names.map(Self.literal).joined(separator: ", ")
        do {
            return try withFullNames(find: {}) {
                try rows(
                    """
                    select 1 from pg_class where relkind = 'v' and relname in (\(list))
                    union all
                    select 1 from pg_proc p join pg_language l on l.oid = p.prolang join pg_namespace n on n.oid = p.pronamespace
                    where l.lanname = 'sql' and n.nspname <> 'pg_catalog' and p.proname in (\(list))
                    limit 1
                    """)
            }.isEmpty
        } catch let error as DatabaseError where error.kind != .canceled { return false }
    }

    /// What the views and the functions in SQL with one of the names say, in any schema. Nil without an answer.
    /// The source of a function is a string in its definition, and is empty where that has statements instead.
    private func definitions(of names: Set<String>) throws -> [String]? {
        let list = names.map(Self.literal).joined(separator: ", ")
        do {
            return try withFullNames(find: {}) {
                try rows(
                    """
                    select pg_get_viewdef(oid) from pg_class where relkind = 'v' and relname in (\(list))
                    union all
                    select case when p.prosrc = '' then pg_get_functiondef(p.oid) else p.prosrc end from pg_proc p join pg_language l on l.oid = p.prolang join pg_namespace n on n.oid = p.pronamespace
                    where l.lanname = 'sql' and n.nspname <> 'pg_catalog' and p.proname in (\(list))
                    """)
            }.compactMap { $0.first ?? nil }
        } catch let error as DatabaseError where error.kind != .canceled { return nil }
    }

    /// For a plain table's own column of a type that has an order, as an
    /// index needs. A `varchar` is compared as text, and its index serves
    /// that; a number compared as text has no use for one. Not known where the
    /// server has not looked at the column's values since it was added: what
    /// it says of them is a guess then. Nor for a type that is not taken but may well have an index, such as `citext` or `jsonb`, nor for texts that are long as a rule. An entry of an index takes 2,704 bytes
    /// at most, and a row with a longer value is refused: of the types
    /// without a fixed length only texts and numbers are taken.
    ///
    /// Where the server lists no most common values, it saw none that stands
    /// out, and each is taken to be in as many rows as the others.
    func indexStatement(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.Index? {
        try await indexStatement(on: condition.column, of: table,
            where: condition.comparison == .text ? "t.typname = 'varchar'" : Self.hasOrder,
            neverWhere: condition.comparison == .text ? "t.typname <> 'varchar' and t.typtype <> 'd'" : "false")
    }

    /// A plan names a sort's collation where it is not the usual one of the
    /// type. One that it does not name is the column's only if that has the usual one too.
    func indexStatement(forOrderBy column: String, on table: CatalogObject) async throws -> PlanAdvice.Index? {
        try await indexStatement(on: column, of: table, where: "a.attcollation = t.typcollation and \(Self.hasOrder)")
    }

    private static let hasOrder = """
        (t.typtype = 'e' or t.typname = 'varchar' or exists (
            select 1 from pg_opclass o join pg_am m on m.oid = o.opcmethod
            where m.amname = 'btree' and o.opcdefault and o.opcintype = t.oid))
        """

    private func indexStatement(on column: String, of table: CatalogObject, where fits: String, neverWhere unfit: String = "false") async throws -> PlanAdvice.Index? {
        try await reading {
            try self.checkIsRestricted()
            let names = table.schema.map { "n.nspname = \(Self.literal($0))" } ?? "n.nspname = pg_catalog.current_schema()"
            let found = try self.withFullNames(find: {}) {
                try self.rows(
                    """
                    select n.nspname,
                           t.typname = 'text' or (t.typname in ('varchar', 'bpchar') and (a.atttypmod < 0 or a.atttypmod - 4 > 675)),
                           coalesce(s.most_common_freqs[1]::float8, (1 - s.null_frac) / d.values),
                           case when d.values > 1 then greatest(1 - s.null_frac - s.most_common_freqs[1]::float8, 0) / (d.values - 1) end,
                           case when \(unfit) then 'unfit'
                               when s.avg_width <= 200 and (t.typlen > 0 or t.typname in ('text', 'varchar', 'bpchar', 'numeric')) and \(fits) then 'fit'
                           end
                    from pg_class c join pg_namespace n on n.oid = c.relnamespace
                        join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
                        join pg_type t on t.oid = a.atttypid
                        left join pg_stats s on s.schemaname = n.nspname and s.tablename = c.relname and s.attname = a.attname and not s.inherited
                        cross join lateral (select case when s.n_distinct > 0 then s.n_distinct::float8
                                                        when s.n_distinct < 0 and c.reltuples > 0 then -s.n_distinct::float8 * c.reltuples end) d (values)
                    where \(names) and c.relname = \(Self.literal(table.name)) and a.attname = \(Self.literal(column))
                      and c.relkind = 'r' and not c.relispartition and n.nspname not in ('pg_catalog', 'information_schema')
                    """)
            }
            guard let row = found.first, let schema = row[0], row[4] != "unfit" else { return nil }
            guard row[4] == "fit" else { throw Self.ownError("It is not known whether an index on this column would help.") }
            let name = { SQLDialect.postgres.identifier($0) }
            // The server names it, as a name must be free in the whole schema.
            // Without `CONCURRENTLY`, every write to the table waits until the index is made.
            return .init(
                sql: "CREATE INDEX CONCURRENTLY ON \(name(schema)).\(name(table.name)) (\(name(column)));",
                note: Self.indexNote(column: column, canBeTooLong: row[1] == "t"),
                mostInOneValue: row[2].flatMap(Double.init), usualInOneValue: row[3].flatMap(Double.init))
        }
    }

    /// The part of a table's rows that a condition on an expression keeps, as
    /// SQL, from what the server knows of the column's values: its most common
    /// ones, and the bounds that divide the others into parts of `o.each`. It is that
    /// of the value compared with, or for a parameter of the most common one.
    private static func partKept(by condition: QueryPlan.Step.Condition) -> String {
        let value = condition.value.flatMap { $0.hasPrefix("$") ? nil : $0 }
        let common = "unnest(s.most_common_vals::text::text[], s.most_common_freqs) m (value, part)"
        // Almost all are null where there are neither.
        let unknown = "1 - s.null_frac"
        if condition.wrapper == .day {
            func day(_ text: String) -> String { "case t.typname when 'timestamp' then \(text)::timestamp::date else \(text)::timestamptz::date end" }
            // The rows between two bounds are divided among the days there.
            let spans = """
                select \(day("m.value")) as first, \(day("m.value")) as last, m.part::float8 as part from \(common)
                union all
                select b.first, b.last, o.each / case when isfinite(b.first) and isfinite(b.last) then b.last - b.first + 1 else 1 end
                from (select \(day("h.value")) as first, lead(\(day("h.value"))) over (order by h.place) as last
                      from unnest(s.histogram_bounds::text::text[]) with ordinality h (value, place)) b
                where b.last is not null
                """
            guard value == nil else { return "(select coalesce(sum(d.part), 0) from (\(spans)) d where \(value!) between d.first and d.last)" }
            return """
                (select coalesce(max(r.part), \(unknown)) from (
                    select sum(d.part) as part from (\(spans)) d
                        cross join lateral (select d.first as day union select d.last) e group by e.day) r)
                """
        }
        // A `character` has spaces at the end that no comparison sees.
        let text = "case t.typname when 'bpchar' then rtrim(v.value) else v.value end"
        let result =
            switch condition.wrapper {
            case .lower: "lower(\(text))"
            case .upper: "upper(\(text))"
            case .trim: "btrim(\(text))"
            default: text
            }
        // As the type it is compared as: 5 and 5.0 are one number.
        let type = value?.firstMatch(of: /'::([a-z ]+)$/).map { String($0.output.1) } ?? "numeric"
        let compared = [.cast, .fallback].contains(condition.wrapper)
            ? "v.value::\(["smallint", "integer", "bigint"].contains(type) ? "numeric" : type)" : result
        // A bound that is there twice has a whole part between, and one that is there once says little.
        let part = "coalesce(sum(v.part), 0) + greatest(count(*) filter (where v.part is null) - 1, 0) * o.each"
        let values = "(select m.value, m.part::float8 as part from \(common) union all select h.value, null from unnest(s.histogram_bounds::text::text[]) h (value)) v"
        // What is not among the common ones has the usual number of rows.
        let usual = "case when s.n_distinct > 0 then o.others / greatest(s.n_distinct - coalesce(cardinality(s.most_common_freqs), 0), 1) else 0 end"
        if let value { return "(select case when count(v.part) > 0 then \(part) else greatest(\(part), \(usual)) end from \(values) where \(compared) = \(value))" }
        return "(select greatest(coalesce(max(r.part), \(unknown)), \(usual)) from (select \(part) as part from \(values) group by \(result)) r)"
    }

    /// There is advice only where the condition keeps few rows, by the
    /// column's statistics: what the plan says is a fixed part of any table.
    /// Without `offset 0` the server would work `o` out again for each value it knows.
    /// An index with another collation than the column's does not serve the column either.
    /// `character` alone would be one character long, so that type is called `bpchar`.
    func unusedIndex(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.UnusedIndex? {
        let isCastToText = condition.wrapper == nil && condition.comparison == .text
        guard condition.wrapper != nil || isCastToText else { return nil }
        let types =
            switch condition.wrapper {
            case .lower, .upper, .trim: "'text', 'varchar', 'bpchar'"
            case .day: "'timestamp', 'timestamptz'"
            case .cast, nil: condition.typesOfValue.map(Self.literal).joined(separator: ", ")
            case .fallback where condition.comparison == .text: "'varchar'"
            case .fallback: "'text', 'varchar', 'bpchar', 'int2', 'int4', 'int8', 'numeric', 'bool', 'date', 'uuid'"
            }
        guard !types.isEmpty else { return nil }
        return try await reading {
            try self.checkIsRestricted()
            let names = table.schema.map { "n.nspname = \(Self.literal($0))" } ?? "n.nspname = pg_catalog.current_schema()"
            let found = try self.withFullNames(find: {}) {
                try self.rows(
                    """
                    select n.nspname, case t.typname when 'bpchar' then 'bpchar' else format_type(t.oid, null) end,
                           t.typname = 'text' or (t.typname in ('varchar', 'bpchar') and (a.atttypmod < 0 or a.atttypmod - 4 > 675)),
                           s.avg_width <= 200
                    from pg_class c join pg_namespace n on n.oid = c.relnamespace
                        join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
                        join pg_type t on t.oid = a.atttypid
                        join pg_stats s on s.schemaname = n.nspname and s.tablename = c.relname and s.attname = a.attname and not s.inherited
                        cross join lateral (
                            select p.others, p.others / greatest(cardinality(s.histogram_bounds::text::text[]) - 1, 1) as each
                            from (select greatest(1 - s.null_frac - coalesce((select sum(f) from unnest(s.most_common_freqs) f), 0), 0)::float8 as others) p offset 0) o
                    where \(names) and c.relname = \(Self.literal(table.name)) and a.attname = \(Self.literal(condition.column))
                      and c.relkind = 'r' and not c.relispartition and n.nspname not in ('pg_catalog', 'information_schema')
                      and exists (select 1 from pg_index i join pg_class x on x.oid = i.indexrelid join pg_am m on m.oid = x.relam
                                  where i.indrelid = c.oid and i.indkey[0] = a.attnum and i.indcollation[0] = a.attcollation
                                    and i.indisvalid and i.indpred is null and m.amname = 'btree')
                      and t.typname in (\(types)) and t.typnamespace = 'pg_catalog'::regnamespace
                      and \(Self.partKept(by: condition)) <= \(PlanAdvice.mostKept)
                    """)
            }
            guard let row = found.first, row.count == 4, let schema = row[0], let type = row[1] else { return nil }
            let name = { SQLDialect.postgres.identifier($0) }
            let column = name(condition.column)
            func index(_ expression: String, _ other: String) -> PlanAdvice.UnusedIndex? {
                guard row[3] == "t" else { return nil }
                return .init(
                    subject: expression,
                    remedy: "An index on \(expression) may help, but makes writes to the table slower. \(other) "
                        + Self.indexNote(column: condition.column, canBeTooLong: row[2] == "t"),
                    sql: "CREATE INDEX CONCURRENTLY ON \(name(schema)).\(name(table.name)) (\(expression));")
            }
            let parameter = condition.value.flatMap { $0.hasPrefix("$") ? $0 : nil }
            func itself(_ subject: String, _ remedy: String) -> PlanAdvice.UnusedIndex { .init(subject: subject, remedy: remedy) }
            switch condition.wrapper {
            case .lower: return index("lower(\(column))", "If all values are in lower case already, compare \(column) itself instead.")
            case .upper: return index("upper(\(column))", "If all values are in upper case already, compare \(column) itself instead.")
            case .trim: return index("btrim(\(column))", "If no value has spaces around it, compare \(column) itself instead.")
            case .day:
                let remedy = parameter.map {
                    "Compare \(column) itself instead: \(column) >= \($0)::date and \(column) < \($0)::date + 1. "
                        + "That takes each value for a whole day. If your client sends it as a timestamp, one with a time of day finds nothing now."
                }
                return itself("the date of \(column)", remedy ?? PlanAdvice.dayRemedy(column))
            case .fallback: return itself("coalesce(\(column), …)", PlanAdvice.fallbackRemedy(column))
            case .cast, nil:
                return itself(
                    "\(column) converted to another type",
                    "Compare \(column) itself with a value of its own type, \(type), such as by a cast of the value instead of the column."
                        + (parameter == nil ? "" : " Each value passed then has to be a valid \(type), written as the server writes it: "
                            + "any other finds nothing now, and would fail or find other rows."))
            }
        }
    }

    /// Those without a row in `pg_stats`, whether or not the server has
    /// counted their rows, as `VACUUM` does. That view leaves out what
    /// this user may not read, and a table that had no rows when it was
    /// analyzed has none there either: neither is known to lack them. Nor
    /// is an empty one that others inherit from: the planner takes it to be empty.
    /// A foreign table is left out, as its server can have the estimates.
    /// `ANALYZE` of a partitioned table is for its partitions too.
    func missingStatistics(among tables: Set<CatalogObject>) async throws -> [CatalogObject: PlanAdvice.MissingStatistics] {
        let tables = Array(tables)
        guard !tables.isEmpty else { return [:] }
        return try await reading {
            try self.checkIsRestricted()
            let found = try self.withFullNames(find: {}) { try self.rows(Self.tablesWithoutStatistics(tables, serverVersion: self.serverVersion)) }
            return found.reduce(into: [:]) { missing, row in
                guard row.count == 5, let place = row[0].flatMap(Int.init), let schema = row[2], let name = row[3], let rows = row[1].flatMap(Int.init) else { return }
                let identifier = { SQLDialect.postgres.identifier($0) }
                let unique = row[4].flatMap { try? JSONDecoder().decode([String: Set<String>].self, from: Data($0.utf8)) }
                missing[tables[place]] = .init(
                    rows: rows, sql: "ANALYZE \(identifier(schema)).\(identifier(name));", uniqueIndexes: unique ?? [:])
            }
        }
    }

    /// What to know before making an index. Of four bytes a character, 675 fit in an entry.
    private static func indexNote(column: String, canBeTooLong: Bool) -> String {
        "Made this way, it does not block writes while it is built, but takes longer and cannot run in a transaction. "
            + "If it fails, drop the invalid index it leaves."
            + (canBeTooLong ? " A row whose \(column) is longer than about 2,700 bytes makes it fail, and is refused once the index is there." : "")
    }

    /// Each by its place, with its rows, what to analyze, and the columns of its unique indexes. The rows are
    /// those that fit in its file, as the planner has it: 28 bytes for each
    /// row, and 32 for a value without a fixed length.
    /// `pg_stats` is read once: joined to, the server may read all of it again for each table.
    private static func tablesWithoutStatistics(_ tables: [CatalogObject], serverVersion: Int32) -> String {
        // Older versions do that with every `with`, and have no word for it.
        let materialized = serverVersion >= 120000 ? "materialized" : ""
        let keyCount = serverVersion >= 110000 ? "i.indnkeyatts" : "i.indnatts"
        let names = tables.enumerated().map { place, table in
            "(\(place), \(table.schema.map(literal) ?? "null")::name, \(literal(table.name))::name)"
        }
        return """
            with recursive known as \(materialized) (
                select distinct s.schemaname, s.tablename from pg_stats s
                where s.tablename in (\(Set(tables.map(\.name)).map(literal).joined(separator: ", ")))
            ), found as (
                select v.place, c.oid
                from (values \(names.joined(separator: ", "))) v (place, schema, name)
                    join pg_namespace n on n.nspname = v.schema
                    join pg_class c on c.relnamespace = n.oid and c.relname = v.name
                where c.relkind in ('r', 'm') and n.nspname not in ('pg_catalog', 'information_schema')
                  and not (c.reltuples = 0 and (c.relpages > 0 or pg_relation_size(c.oid) = 0)) and not row_security_active(c.oid)
                  and not (c.relhassubclass and pg_relation_size(c.oid) = 0)
                  and exists (select 1 from pg_attribute a
                              where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
                                and coalesce(a.attstattarget, -1) <> 0 and has_column_privilege(c.oid, a.attnum, 'select'))
                  and not exists (select 1 from known k where k.schemaname = n.nspname and k.tablename = c.relname)
            ), above(place, oid) as (
                select place, oid from found
                union all
                select above.place, i.inhparent from above join pg_class c on c.oid = above.oid and c.relispartition
                    join pg_inherits i on i.inhrelid = c.oid
            )
            select found.place,
                   (pg_relation_size(found.oid) / (
                       select 28 + coalesce(sum(case when a.attlen > 0 then a.attlen else 32 end), 0) from pg_attribute a
                       where a.attrelid = found.oid and a.attnum > 0 and not a.attisdropped))::bigint,
                   n.nspname, c.relname,
                   (select json_object_agg(x.relname, (
                        select json_agg(a.attname) from pg_attribute a
                        where a.attrelid = i.indrelid and a.attnum = any((i.indkey::int2[])[0:\(keyCount) - 1])))
                    from pg_index i join pg_class x on x.oid = i.indexrelid
                    where i.indrelid = found.oid and i.indisunique and i.indexprs is null)
            from found join above on above.place = found.place
                join pg_class c on c.oid = above.oid and not c.relispartition
                join pg_namespace n on n.oid = c.relnamespace
            """
    }

    /// Without an answer, a plan is read by what it says alone. One that the
    /// user stops ends the reading of the plan too.
    var whatPlansLeaveOut: PostgresPlan.Server {
        func ask(_ sql: String) throws -> [[String?]]? {
            do { return try withFullNames(find: {}) { try rows(sql) } } catch let error as DatabaseError where error.kind != .canceled { return nil }
        }
        return .init(
            aggregates: {
                try ask("select distinct p.proname from pg_aggregate a join pg_proc p on p.oid = a.aggfnoid")
                    .map { Set($0.compactMap { $0.first ?? nil }) }
            },
            rows: { tables in
                let tables = Array(tables)
                let found = try ask(Self.rowsOfTables(tables)) ?? []
                return found.reduce(into: [:]) { known, row in
                    guard row.count == 2, let place = row[0].flatMap(Int.init), let rows = row[1].flatMap(Double.init) else { return }
                    known[tables[place]] = rows
                }
            })
    }

    /// The rows of each table by itself, counted as in `statistics(ofRelation:)`.
    /// All in one query, as a table can have a thousand partitions.
    private static func rowsOfTables(_ tables: [PostgresPlan.Table]) -> String {
        let names = tables.enumerated().map { "(\($0), \(literal($1.schema))::name, \(literal($1.name))::name)" }
        return """
            select place, case when size = 0 then 0
                               when tuples < 0 then null
                               when relkind = 'f' then nullif(tuples, 0)
                               when relpages > 0 then round(tuples / relpages * (size / current_setting('block_size')::float8))
                          end
            from (
                select v.place, c.relkind, c.reltuples::float8 as tuples, c.relpages,
                       case when c.relkind <> 'f' then pg_relation_size(c.oid) end as size
                from (values \(names.joined(separator: ", "))) v (place, schema, name)
                    join pg_namespace n on n.nspname = v.schema
                    join pg_class c on c.relnamespace = n.oid and c.relname = v.name
                where c.relkind in ('r', 'm', 'f')
            ) part
            """
    }

    /// Before version 16 a plan for any value is one of a named statement,
    /// and that is given values all the same. The plan has no use for them,
    /// but for leaving out partitions.
    private func explainForAnyValue(_ sql: String, _ parameters: Int) throws -> String? {
        // The setting is new in version 12.
        guard serverVersion >= 120000 else {
            throw Self.ownError("Before PostgreSQL 12, a statement with parameters cannot be planned. Write values in their place.")
        }
        let name = "ttyrant_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        _ = try runBlocking("set local plan_cache_mode = force_generic_plan", rowLimit: 0)
        _ = try runBlocking("prepare \(name) as \(sql)", rowLimit: 0)
        // A rollback does not take the name back. In one message with it, as
        // a pooler may send the next one elsewhere.
        defer { _ = try? runBlocking("rollback; deallocate \(name)", rowLimit: 0, isCancelable: false) }
        try limitTime()
        let nulls = Array(repeating: "null", count: parameters).joined(separator: ", ")
        do {
            return try rows("explain (format json, verbose) execute \(name)(\(nulls))").first?.first ?? nil
        } catch let error as DatabaseError where ["23502", "23514"].contains(error.code) {
            throw Self.ownError(
                "Before PostgreSQL 16, a statement cannot be planned when a parameter's type refuses null. Write values in place of the parameters.")
        }
    }
}

/// Reads what `EXPLAIN (FORMAT JSON)` says.
enum PostgresPlan {
    /// What is wrong with a statement that the server could not parse. Not in
    /// the server's words: a type's check runs then, and what it says can
    /// quote a row, with no sign that a function said it.
    static func describe(_ error: inout DatabaseError, in sql: String) {
        let problem: String? =
            switch error.code {
            case "42601": error.position == nil ? "It has a syntax error, or is more than one statement" : "It has a syntax error"
            case "42P01": "There is no such table"
            case "42703": "There is no such column"
            case "42883": "There is no function or operator for these types"
            case "42704": "There is no such type or object"
            case "3F000": "There is no such schema"
            case "42702": "More than one table has this column"
            case "42725": "More than one function or operator fits"
            case "42712": "Two tables have the same name here"
            case "42803": "It groups rows wrongly"
            case "42804": "The types do not match"
            case "42P18": "The type of a parameter cannot be told"
            case "42P02": "There is no such parameter"
            case "42P10": "A column is referred to wrongly"
            case "22P02": "A value is not of its type"
            default: nil
            }
        if let problem { error.setMessageForReview(problem, in: sql) }
    }

    /// Whether partitions were left out when the plan was about to be run,
    /// which goes by the values of its parameters.
    static func leavesPartitionsOut(_ steps: [QueryPlan.Step]) -> Bool {
        steps.contains { step in
            step.details.contains { $0.label == "Subplans Removed" && $0.value != "0" } || leavesPartitionsOut(step.steps)
        }
    }

    /// A table, a materialized view or a foreign table.
    struct Table: Hashable {
        var schema: String
        var name: String
    }

    /// What a plan does not say and the server can be asked, each once for a
    /// statement at most.
    struct Server {
        /// The names of all aggregates. Nil where it has no answer.
        var aggregates: () throws -> Set<String>? = { nil }
        /// How many rows the planner takes each table to have, of those it knows.
        var rows: (Set<Table>) throws -> [Table: Double] = { _ in [:] }
        /// How many parameters the statement has itself.
        var parameters = 0
    }

    /// Empty for a statement that has no plan. The server is only asked for what the plan needs.
    static func steps(fromJSON text: String, asking server: Server = Server()) throws -> [QueryPlan.Step] {
        guard let statements = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any] else {
            throw DatabaseError(kind: .query, message: "The server's plan could not be read.")
        }
        // More than one where a rule rewrites the statement.
        return try statements.compactMap { ($0 as? [String: Any])?["Plan"] as? [String: Any] }.map { try Statement($0, server).step }
    }

    /// What has a field of its own in a step.
    private static let ownKeys: Set = [
        "Node Type", "Relation Name", "Schema", "Index Name", "Total Cost", "Plan Rows", "Plans",
    ]

    private static func step(_ node: Node) -> QueryPlan.Step {
        let json = node.json, rowCount = node.number("Plan Rows")
        return QueryPlan.Step(
            role(node.type, json), name: node.type, table: json["Relation Name"] as? String, schema: json["Schema"] as? String,
            index: json["Index Name"] as? String, cost: node.number("Total Cost"), rowCount: rowCount,
            timesRun: node.runs > 1 ? node.runs : nil, ownCost: node.isLeftOut || node.hasUnknownCost ? nil : node.number("Total Cost").map { _ in node.paid },
            totalRows: node.isLeftOut ? nil : rowCount.map { $0 * node.runs }, isPerProcess: node.isPerProcess,
            details: json.filter { !ownKeys.contains($0.key) }.sorted { $0.key < $1.key }.compactMap { key, value in
                text(value).map { .init(key, $0) }
            },
            isSelective: json.keys.contains { $0 == "Filter" || $0.hasSuffix(" Cond") },
            lookup: lookup(of: node), conditions: conditions(of: node), testedCount: testedCount(of: node), firstRows: firstRows(of: node), steps: node.children.map(step))
    }

    /// A table read by a bitmap is looked up as the steps inside it say.
    private static func lookup(of node: Node) -> QueryPlan.Step.Lookup? {
        switch node.type {
        case "Bitmap Heap Scan": return node.outer.flatMap(lookup)
        case "BitmapOr", "BitmapAnd":
            let parts = node.children.compactMap(lookup)
            guard parts.count == node.children.count, !parts.isEmpty else { return nil }
            return node.type == "BitmapOr" ? .any(parts) : .all(parts)
        default:
            guard let index = node.json["Index Name"] as? String, let condition = node.json["Index Cond"] as? String else { return nil }
            return .index(index, columns: columnsLookedUp(in: condition))
        }
    }

    private static func conditions(of node: Node) -> [QueryPlan.Step.Condition] {
        guard node.type == "Seq Scan", node.isReadToItsEnd, let filter = node.json["Filter"] as? String, let rows = node.number("Plan Rows"),
            case let rowsKept = rows * (node.isParallel ? node.processes : 1)
        else { return [] }
        guard let comparisons = comparisons(in: filter) else {
            return wrappedColumn(in: filter).map {
                [.init(
                    column: $0.name, comparison: $0.as, rowsKept: rowsKept, wrapper: $0.wrapper,
                    typesOfValue: $0.wrapper == .cast ? typesOfValue(in: filter) : [], value: value(in: filter))]
            } ?? []
        }
        // The value is only read where it is all there is.
        if comparisons.count == 1, let only = comparisons.first, !only.isRange {
            return [.init(
                column: only.column, comparison: only.as, rowsKept: rowsKept,
                typesOfValue: only.as == .text ? typesOfValue(in: filter) : [], value: value(in: filter))]
        }
        return comparisons.reduce(into: []) { found, each in
            if let place = found.firstIndex(where: { $0.column == each.column && $0.comparison == each.as }) {
                // With one value there too, it is for no more than that.
                if !each.isRange { found[place].isRange = false }
            } else {
                found.append(.init(column: each.column, comparison: each.as, rowsKept: rowsKept, isRange: each.isRange))
            }
        }
    }

    /// What a column or an expression is compared with by `=`, at the end of a filter.
    private static func value(in filter: String) -> String? {
        filter.firstMatch(of: /\ = (\$[0-9]+|-?[0-9.]+|'(?:[^']|'')*'::[a-z ]+)\)$/).map { String($0.output.1) }
    }

    /// The types that write the value in `((o.n)::text = '5'::text)` the same
    /// way, so that the column can be compared with it as it is: as a text,
    /// `'05'` is no integer's, and no `character` ends in a space. All of them for a parameter.
    static func typesOfValue(in filter: String) -> [String] {
        if filter.hasSuffix(")"), filter.contains(/\ = \$[0-9]+\)$/) { return ["int2", "int4", "int8", "uuid", "bpchar"] }
        guard let match = filter.firstMatch(of: /::(?<cast>text|numeric|double precision) = (?:'(?<text>(?:[^']|'')*)'::[a-z ]+|(?<number>-?[0-9.]+))\)$/),
            let value = match.text ?? match.number
        else { return [] }
        var types: [String] = []
        // As a number, `5.0` is 5.
        let digits = match.cast == "text" ? value : value.prefix { $0 != "." }
        if digits.wholeMatch(of: /0|-?[1-9][0-9]*/) != nil {
            if Int16(digits) != nil { types.append("int2") }
            if Int32(digits) != nil { types.append("int4") }
            if Int64(digits) != nil { types.append("int8") }
        }
        guard match.cast == "text" else { return types }
        if value.wholeMatch(of: /[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/) != nil { types.append("uuid") }
        if !value.hasSuffix(" ") { types.append("bpchar") }
        return types
    }

    /// The column in `(lower((o.name)::text) = 'x'::text)`, or in another
    /// expression on one column alone that something better can be said for.
    /// Only where it is compared with one value by `=`.
    static func wrappedColumn(in filter: String) -> (name: String, as: QueryPlan.Step.Condition.Comparison, wrapper: QueryPlan.Step.Condition.Wrapper)? {
        let sides =
            /\((?<left>.+) = (?<value>\$[0-9]+|-?[0-9.]+|'(?:[^']|'')*'::(?:text|character varying|character|bpchar|date|smallint|integer|bigint|numeric|double precision|uuid|boolean|timestamp with(?:out)? time zone))\)/
            .dotMatchesNewlines()
        guard let match = filter.wholeMatch(of: sides) else { return nil }
        var left = match.left
        let value = match.value
        // `infinity` has no day after it, and a time of day is not what a day is compared with.
        let isDay = value.hasPrefix("$") || (value.hasSuffix("::date") && value.dropFirst().first?.isNumber == true)
        /// The name in `o.name`, or in `(o.name)::text`.
        func name(_ text: Substring) -> String? {
            let column = #/(?:(?:"(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*)\.)?(?:"(?<quoted>(?:[^"]|"")+)"|(?<plain>[\p{L}_][\p{L}\p{N}_$]*))/#
            let bare = text.hasPrefix("(") && text.hasSuffix(")::text") ? text.dropFirst().dropLast(")::text".count) : text
            guard let match = bare.wholeMatch(of: column) else { return nil }
            return match.quoted.map { $0.replacingOccurrences(of: "\"\"", with: "\"") } ?? match.plain.map(String.init)
        }
        if let call = left.wholeMatch(of: /(lower|upper|btrim|date)\(([^,]+)\)/) {
            let wrapper: QueryPlan.Step.Condition.Wrapper = switch call.output.1 { case "lower": .lower case "upper": .upper case "btrim": .trim default: .day }
            guard wrapper != .day || isDay else { return nil }
            return name(call.output.2).map { ($0, .itself, wrapper) }
        }
        if let call = left.wholeMatch(of: /TRIM\(BOTH FROM (.+)\)/) { return name(call.output.1).map { ($0, .itself, .trim) } }
        if isDay, let cast = left.wholeMatch(of: /\((.+)\)::date/) { return name(cast.output.1).map { ($0, .itself, .day) } }
        // A whole number, as what has a fraction is no value of the column.
        if let cast = left.wholeMatch(of: /\((.+)\)::(?:numeric|double precision)/), value.wholeMatch(of: /'?-?[0-9]+(?:\.0*)?(?:'::.+)?/) != nil {
            return name(cast.output.1).map { ($0, .itself, .cast) }
        }
        // Not of a `character`: that is compared as a text then, also without the `coalesce`.
        if left.hasPrefix("(COALESCE("), left.hasSuffix("::character varying))::text") { left = left.dropFirst().dropLast(")::text".count) }
        if let call = left.wholeMatch(of: /COALESCE\((.+), (-?[0-9.]+|'(?:[^']|'')*'::[a-z ]+)\)/),
            QueryPlan.Step.Condition.areDifferent(String(call.output.2), String(value)) {
            // A `varchar` is compared as text in any case, and no other type is.
            return name(call.output.1).map { ($0, call.output.1.hasSuffix(")::text") ? .text : .itself, .fallback) }
        }
        return nil
    }

    private static func testedCount(of node: Node) -> QueryPlan.Step.TestedCount? {
        // Where a limit stops it, the server guesses how many rows it takes to find enough.
        guard let test = node.countTest, !node.mayStopEarly, node.timesPaid >= node.runs * 0.99, let least = node.leastCounted else { return nil }
        return .init(test, runs: node.timesPaid, leastRuns: node.timesPaid * least, isUsedElsewhere: node.isCountUsedElsewhere)
    }

    /// What a subquery does, without its own names and its numbers, to be told
    /// from another by. The server copies a count that the statement has once,
    /// where it merges a view or a query in `FROM`, and gives the copy's tables other names.
    private static func shape(of subquery: Node) -> String {
        func all(_ node: Node) -> [Node] { [node] + node.children.flatMap(all) }
        let nodes = all(subquery)
        var names: [String: String] = [:]
        for node in nodes {
            for name in [node.json["Alias"] as? String, node.subplanName].compactMap({ $0 }) where !name.isEmpty && names[name] == nil {
                names[name] = "#\(names.count)"
            }
        }
        func plain(_ text: String) -> String {
            text.replacing(/'(?:[^']|'')*'|"(?<quoted>(?:[^"]|"")+)"(?=\.)|(?<bare>[\p{L}_][\p{L}\p{N}_$]*)(?=\.)|(?<plan>(?:SubPlan|InitPlan) \w+)/) { match in
                let name = match.output.quoted.map { $0.replacingOccurrences(of: "\"\"", with: "\"") } ?? (match.output.bare ?? match.output.plan).map(String.init)
                return name.flatMap { names[$0] } ?? String(match.output.0)
            }
        }
        func shape(_ node: Node) -> String {
            let texts = node.texts.filter { $0.key != "Alias" }.map { "\($0.key): \(plain($0.text))" }.sorted()
            return "(" + (texts + node.children.map(shape)).joined(separator: "\n") + ")"
        }
        return shape(subquery)
    }

    /// What a subquery's count is compared for, where it counts all its rows
    /// and every step that names it only compares it: `((SubPlan 1) > 0)`.
    /// One with a `GROUP BY` can give no row, or several.
    private static func countTest(of subquery: Node, in all: [Node]) -> QueryPlan.Step.CountTest? {
        guard subquery.type == "Aggregate", subquery.json["Strategy"] as? String == "Plain",
            subquery.json["Filter"] == nil, subquery.json["Group Key"] == nil, subquery.json["Grouping Sets"] == nil,
            let output = subquery.json["Output"] as? [String], output.count == 1, output[0].wholeMatch(of: /count\((?:\*|[0-9]+)\)/) != nil
        else { return nil }
        let name = subquery.subplanName
        var found: QueryPlan.Step.CountTest?
        for (_, text) in all.flatMap(\.texts) where Node.says(name, in: text) {
            let tests = countTests(of: name, in: text)
            guard let test = found ?? tests.first ?? nil, tests.allSatisfy({ $0 == test }) else { return nil }
            found = test
        }
        return found
    }

    /// The part of a subquery's runs that its steps need for the rows they
    /// give. The server has it in the cost for every row, and tests what is
    /// cheaper first: each row that passes was counted for, and the others may not have been.
    private static func leastCounted(_ subquery: Node, by users: [Node]) -> Double? {
        var all = 0.0, least = 0.0
        for user in users {
            guard let use = user.uses.first(where: { $0.subquery === subquery }), use.runs > 0 else { return nil }
            var part = 1.0
            for (key, text) in user.texts(naming: subquery) {
                for comparison in comparisons(of: subquery.subplanName, in: text) {
                    guard let comparison,
                        let isAlone = QueryPlan.Step.CountTest.isAlone(from: comparison.start, in: text, escapesWithBackslash: false),
                        isAlone || key == "Filter"
                    else { return nil }
                    guard !isAlone else { continue }
                    // The server never says less than 1, also where there is none.
                    guard user.rows > 1 else { return nil }
                    part = min(part, user.rows / use.runs)
                }
            }
            all += user.runs * use.runs
            least += user.runs * use.runs * part
        }
        return all > 0 ? least / all : nil
    }

    /// For each time that a text names a subquery, what it is compared for there.
    static func countTests(of name: String, in text: String) -> [QueryPlan.Step.CountTest?] { comparisons(of: name, in: text).map { $0?.test } }

    /// The same, with where each comparison starts.
    private static func comparisons(of name: String, in text: String) -> [(test: QueryPlan.Step.CountTest, start: String.Index)?] {
        text.ranges(of: name).filter { Node.says(name, in: String(text[$0.lowerBound...].prefix(name.count + 1))) }.map { range in
            let before = text[..<range.lowerBound], after = text[range.upperBound...]
            if before.hasSuffix("(("), let match = after.prefixMatch(of: /\) (<>|[<>]=|[<>=]) (?:([0-9]+)|'([0-9]+)'::bigint)\)/) {
                let start = text.index(range.lowerBound, offsetBy: -2)
                return QueryPlan.Step.CountTest("\(match.output.1)\(match.output.2 ?? match.output.3 ?? "")").map { ($0, start) }
            }
            if after.hasPrefix("))"), let match = before.firstMatch(of: /\((?:([0-9]+)|'([0-9]+)'::bigint) (<>|[<>]=|[<>=]) \($/) {
                return QueryPlan.Step.CountTest("\(match.output.1 ?? match.output.2 ?? "")\(match.output.3)").map { ($0, match.range.lowerBound) }
            }
            return nil
        }
    }

    /// For a sort right above a scan of a whole table, and below a limit with
    /// nothing in between that leaves rows out. In a parallel plan each process sorts its part, and a gather merges them.
    private static func firstRows(of sort: Node) -> QueryPlan.Step.FirstRows? {
        guard sort.type == "Sort", let keys = sort.json["Sort Key"] as? [String], keys.count == 1, let column = sortedColumn(in: keys[0]),
            let inside = sort.outer, let scan = inside.type == "Gather" ? inside.outer : inside,
            scan.type == "Seq Scan", scan.json["Filter"] == nil, scan.isReadToItsEnd
        else { return nil }
        var last = sort
        while last.relationship == "Outer", let above = last.parent, passesAllRows(above) { last = above }
        guard last.relationship == "Outer", let limit = last.parent, limit.type == "Limit", last.run > 0 else { return nil }
        // Subqueries that run once are in the limit's cost, an `EXISTS` only up to its first row.
        let others = limit.inner.filter { $0.relationship == "InitPlan" }
            .reduce(0) { $0 + ($1.number("Plan Width") == 0 ? $1.start + $1.run / $1.rows : $1.cost) }
        // The plan does not say what an offset passes over, but the limit pays for those rows too.
        let paid = (limit.cost - others - last.start) / last.run
        return .init(column: column, share: min(max(paid, limit.rows / last.rows), 1))
    }

    /// Whether a step gives each row it takes, in the same order.
    private static func passesAllRows(_ node: Node) -> Bool {
        switch node.type {
        case "Gather Merge", "LockRows": true
        case "Result": node.json["Filter"] == nil && node.json["One-Time Filter"] == nil
        default: false
        }
    }

    /// The column in `o.at` or `o.at DESC`. An index gives nulls last, or first from its other end,
    /// and the plan names them only where they are elsewhere. It also names a collation or an operator that is not the usual one.
    static func sortedColumn(in key: String) -> String? {
        let pattern = /(?:"(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*)\.(?:"(?<quoted>(?:[^"]|"")+)"|(?<plain>[\p{L}_][\p{L}\p{N}_$]*))(?: DESC)?/
        guard let match = key.wholeMatch(of: pattern) else { return nil }
        return match.quoted.map { $0.replacingOccurrences(of: "\"\"", with: "\"") } ?? match.plain.map(String.init)
    }

    /// The column in `(o.id = 5)`, or in `((o.at >= '…'::date) AND (o.at < '…'::date))`.
    /// Not in a range against parameters: the server takes that for a fixed
    /// part of any table. Nor in a comparison with a collation of its own,
    /// which an index in the column's does not serve.
    static func column(in filter: String) -> (name: String, as: QueryPlan.Step.Condition.Comparison, isRange: Bool)? {
        QueryPlan.Step.Condition.column(in: filter, and: " AND ", comparison)
    }

    /// The same of each comparison, where they are of several columns.
    static func comparisons(in filter: String) -> [(column: String, as: QueryPlan.Step.Condition.Comparison, isRange: Bool, text: Substring)]? {
        QueryPlan.Step.Condition.comparisons(in: filter, and: " AND ", comparison)
    }

    /// The comparison that a text starts with.
    private static func comparison(
        _ text: Substring
    ) -> (column: String, as: QueryPlan.Step.Condition.Comparison, isRange: Bool, end: String.Index)? {
        // A name, then `::text` where a `varchar` is compared as one.
        let left =
            #/\((?<cast>\()?(?:(?:"(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*)\.)?(?:"(?<quoted>(?:[^"]|"")+)"|(?<plain>[\p{L}_][\p{L}\p{N}_$]*))(?<text>\)::text)? (?<sign>=|<=|>=|<|>) /#
        // A number, or a text with its type.
        let value =
            /(?:-?[0-9.]+(?:e[+-]?[0-9]+)?|'(?:[^']|'')*'::(?:character varying|double precision|bit varying|(?:(?:"(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*)\.)?(?:"(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*))(?:\([0-9,]+\))?(?: with(?:out)? time zone)?)\)/
        guard let match = text.prefixMatch(of: left), (match.cast == nil) == (match.text == nil) else { return nil }
        let isRange = match.sign != "=", rest = text[match.range.upperBound...]
        guard let end = rest.prefixMatch(of: value)?.range.upperBound
            ?? (isRange ? nil : rest.prefixMatch(of: /\$[0-9]+\)/)?.range.upperBound)
        else { return nil }
        let name = match.quoted.map { $0.replacingOccurrences(of: "\"\"", with: "\"") } ?? match.plain.map(String.init)
        return name.map { ($0, match.text == nil ? .itself : .text, isRange, end) }
    }

    /// The columns in `((o.id = 5) AND ((o.code)::text = ANY (…)))` that have to equal something.
    static func columnsLookedUp(in condition: String) -> [String] {
        let name = #"(?:(?:"(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*)\.)?("(?:[^"]|"")+"|[\p{L}_][\p{L}\p{N}_$]*)"#
        // A text is passed over whole. Where a type is compared as another, it is written after the column.
        let pattern = #"'(?:[^']|'')*'|\(\#(name) = |\(\(\#(name)\)::[\p{L}_][^()=']*(?:\([0-9,]+\))? = "#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: condition, range: NSRange(condition.startIndex..., in: condition)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: condition) ?? Range(match.range(at: 2), in: condition) else { return nil }
            let found = String(condition[range])
            return found.hasPrefix("\"") ? found.dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"") : found
        }
    }

    /// The names in a statement, outside its strings and comments: a bare one in lower case, as the server reads it.
    static func names(in sql: String) -> Set<String> { namesAndAliases(in: sql).names }

    /// The same, and those of them that come right before a parenthesis, as an alias
    /// that renames columns does: `from orders o (a, b)`. Not the table of `insert into orders (a, b)`.
    static func namesAndAliases(in sql: String) -> (names: Set<String>, renaming: Set<String>) {
        var units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: units, dialect: .postgres) where [.string, .comment].contains(token.kind) {
            for place in token.range.location..<min(NSMaxRange(token.range), units.count) { units[place] = 0x20 }
        }
        var names: Set<String> = [], renaming: Set<String> = []
        /// The name that may come right before, whether it is the table that an `INSERT` is into, and whether a part of it follows.
        var last: String?, isTarget = false, isInto = false, isPart = false
        for match in String(decoding: units, as: UTF16.self).matches(of: /"((?:[^"]|"")+)"|([\p{L}_][\p{L}\p{N}_$]*)|\S/) {
            let name = match.output.1.map { $0.replacingOccurrences(of: "\"\"", with: "\"") } ?? match.output.2.map { $0.lowercased() }
            if let name { names.insert(name) }
            if match.output.0 == "(", let last, !isTarget { renaming.insert(last) }
            if match.output.0 == "." { isPart = true; continue }
            if !isPart { isTarget = isInto }
            (last, isPart) = (name, false)
            isInto = match.output.2?.lowercased() == "into"
        }
        return (names, renaming)
    }

    /// The steps without what is said of a column that may have another name in
    /// its table: a plan has the one that the table's alias gives it. That alias can be in
    /// the statement, or in a view or a function there, or in one that those read: `definitions` has what they say.
    static func leavingOutRenamed(
        _ steps: [QueryPlan.Step], in sql: String, definitions: (Set<String>) throws -> [String]?
    ) rethrows -> [QueryPlan.Step] {
        func all(_ steps: [QueryPlan.Step]) -> [QueryPlan.Step] { steps.flatMap { [$0] + all($0.steps) } }
        guard all(steps).contains(where: { !$0.conditions.isEmpty || $0.firstRows != nil }) else { return steps }
        var (names, renaming) = namesAndAliases(in: sql)
        var asked: Set<String> = [], isKnown = true
        while isKnown, !names.isSubset(of: asked) {
            let found = try definitions(names.subtracting(asked))
            asked = names
            isKnown = found != nil
            for text in found ?? [] {
                let inside = namesAndAliases(in: text)
                names.formUnion(inside.names)
                renaming.formUnion(inside.renaming)
            }
        }
        func scan(in step: QueryPlan.Step) -> QueryPlan.Step? { step.table != nil ? step : step.steps.first.flatMap(scan) }
        func checked(_ step: QueryPlan.Step) -> QueryPlan.Step {
            var step = step
            if !step.conditions.isEmpty || step.firstRows != nil {
                let alias = scan(in: step)?.details.first { $0.label == "Alias" }?.value ?? ""
                // The second `o` in a plan is `o_1`.
                if !isKnown || !renaming.isDisjoint(with: [alias, alias.replacing(/_\d+$/, with: "")]) { (step.conditions, step.firstRows) = ([], nil) }
            }
            step.steps = step.steps.map(checked)
            return step
        }
        return steps.map(checked)
    }

    /// Whether what a filter compares has no collation: only numbers and what is no text.
    static func comparesNoText(_ filter: String) -> Bool {
        let value =
            /(?:=|<|>) (?:-?[0-9.]+(?:e[+-]?[0-9]+)?|'(?:[^']|'')*'::(?:smallint|integer|bigint|numeric|real|double precision|date|timestamp|time|interval|uuid|boolean|oid)\b[^)]*(?:\([0-9]+\))?[^)]*)\)/
        // Each comparison has one sign, and a sign in a text only makes for more of them.
        return filter.matches(of: value).count == filter.matches(of: #/[=<>]=? /#).count
    }

    /// The steps without the conditions on texts that may be compared under
    /// another collation than the column's, as no index in the column's
    /// serves those. A plan does not show one that is on the column. It can
    /// be in the statement, or in a view or a function there: `areTables`
    /// says whether the names have none of those.
    static func leavingOutCollations(
        _ steps: [QueryPlan.Step], in sql: String, areTables: (Set<String>) throws -> Bool
    ) rethrows -> [QueryPlan.Step] {
        let names = names(in: sql)
        var known: Bool?
        func checked(_ step: QueryPlan.Step) throws -> QueryPlan.Step {
            var step = step
            let filter = step.conditions.isEmpty ? nil : step.details.first { $0.label == "Filter" }?.value
            // In an expression on a column there is only that one.
            let texts = if let compared = filter.flatMap(comparisons) {
                Set(compared.filter { !comparesNoText(String($0.text)) }.map(\.column))
            } else { filter.map(comparesNoText) == false ? Set(step.conditions.map(\.column)) : [] }
            if step.conditions.contains(where: { texts.contains($0.column) }) {
                if known == nil { known = try !names.contains("collate") && areTables(names) }
                if known != true || !names.contains(step.table ?? "") {
                    for place in step.conditions.indices where texts.contains(step.conditions[place].column) { step.conditions[place].isInDoubt = true }
                    // By itself it gets none. Among others it still counts for which is best.
                    if step.conditions.allSatisfy(\.isInDoubt) { step.conditions = [] }
                }
            }
            step.steps = try step.steps.map(checked)
            return step
        }
        return try steps.map(checked)
    }

    /// A step as the server has it, and what is worked out for it.
    private final class Node {
        let json: [String: Any]
        let type: String
        let children: [Node]
        /// What the server says of it, by key.
        let texts: [(key: String, text: String)]
        private(set) weak var parent: Node?

        /// How often it runs, in all.
        var runs = 1.0
        /// How often what is inside it runs for that: less, for a step that
        /// keeps the rows it has read.
        var runsInside = 1.0
        /// How often its rows are read, which is more for a subquery that is kept in a hash.
        var reads: Double { max(timesRead ?? runs, runs) }
        var timesRead: Double?
        var isPerProcess = false
        /// Whether nothing above it stops it early, as a limit does, or a loop that looks for one match.
        var isReadToItsEnd: Bool {
            // One whole run at least: a later part of an `Append` may never start.
            rowsPaid >= max(timesPaid, 1) * 0.99 && isReached(isStartEnough: false)
        }
        /// Whether it is a join that looks for one match only.
        var stopsAtOne: Bool {
            ["Semi", "Anti"].contains(json["Join Type"] as? String ?? "") || (json["Inner Unique"] as? Bool) == true
        }
        /// Whether how many rows it or a step inside it gives is a mere guess of the server's.
        func isGuess(parameters: Int) -> Bool {
            if ["Function Scan", "Table Function Scan", "CTE Scan", "WorkTable Scan", "ProjectSet"].contains(type) { return true }
            // The plan does not show what the limit is.
            if type == "Limit", parameters > 0 { return true }
            // At least 1 for each partition, also where there is none.
            if ["Append", "Merge Append"].contains(parent?.type), rows <= 1, json["Filter"] != nil { return true }
            // A range, or a list, against what is not known yet. For one value it goes by the usual number of rows.
            let isUnknown = texts.contains { key, text in
                (key.hasSuffix("Filter") || key.hasSuffix("Cond"))
                    && text.matches(of: /(.{0,3})(?:\$\d+|\(InitPlan \w+\))/).contains { !$0.output.1.hasSuffix(" = ") || $0.output.1.hasPrefix("<") }
            }
            return isUnknown || inner.contains { $0.relationship != "InitPlan" && $0.isGuess(parameters: parameters) }
        }
        /// Whether something above it may stop it early that its cost does not show.
        var mayStopEarly: Bool { !isReached(isStartEnough: false) }
        /// Whether it runs at all, as far as the plan can tell.
        private var isStarted: Bool { timesPaid >= 0.99 && isReached(isStartEnough: true) }

        /// Whether the steps above it read it to its end, or only start it where that is enough.
        private func isReached(isStartEnough: Bool) -> Bool {
            var node = self
            // Whether all its rows are taken once the step that `node` is at starts.
            var isTakenWhole = isStartEnough
            let isReader = isStartEnough || type == "CTE Scan"
            // Whether a condition that is checked once, before anything is read, can keep it from starting.
            var isGated = false
            while let above = node.parent {
                // A `WITH` query is read as what takes its rows asks for them, and is charged whole too. One that writes always runs to its end.
                if node.isWithQuery { return !isGated && (node.type == "ModifyTable" || (isTakenWhole ? node.hasStartedReader() : node.hasReaderToItsEnd())) }
                // What looks for one row or match starts what is inside it all the same.
                if !(isStartEnough && isTakenWhole) {
                    // An `EXISTS` takes no column, only whether there is a row. Made before the rest, it is charged as if read whole.
                    if ["SubPlan", "InitPlan"].contains(node.relationship), node.number("Plan Width") == 0 { return false }
                    if above.type == "Nested Loop", node.relationship == "Inner", above.stopsAtOne { return false }
                    // It stops once the number it gives is past what is asked for.
                    if above.type == "WindowAgg", above.json["Run Condition"] != nil, !isTakenWhole { return false }
                }
                // A plan does not show whether a step gets to ask for a subquery. A `WITH` query that is only read in one may never run.
                if ["SubPlan", "InitPlan"].contains(node.relationship), isReader { return !isGated && node.hasStartedUser() }
                if node.relationship == "Outer", above.json["One-Time Filter"] != nil { isGated = true }
                // One that is made once is listed above the steps that use it.
                if above.type == "Append", node.relationship == "InitPlan", !node.isUsedInFirstPart(of: above) { isTakenWhole = false }
                let isGrouping = above.type == "Aggregate" && above.json["Strategy"] as? String != "Sorted"
                if node.relationship == "Outer", ["Sort", "Hash"].contains(above.type) || isGrouping { isTakenWhole = true }
                // These start only once the part before them is read to its end.
                let isLaterPart = above.type == "Append" && node.relationship == "Member" && above.children.first { $0.relationship == "Member" } !== node
                if isLaterPart || (above.type == "Recursive Union" && node.relationship == "Inner") { isTakenWhole = false }
                node = above
            }
            return !(isReader && isGated)
        }

        private var isWithQuery: Bool { relationship == "InitPlan" && subplanName.hasPrefix("CTE ") }
        /// The steps that read this `WITH` query.
        private var readers: [Node] {
            func all(in node: Node) -> [Node] { (node.withQueryRead === self ? [node] : []) + node.children.flatMap(all) }
            return parent.map(all) ?? []
        }
        private func hasReaderToItsEnd() -> Bool { answer(\.readToItsEnd) { self.readers.contains(where: \.isReadToItsEnd) } }
        private func hasStartedReader() -> Bool { answer(\.readAtAll) { self.readers.contains(where: \.isStarted) } }
        /// Whether a step that is sure to ask for this subquery starts.
        private func hasStartedUser() -> Bool { answer(\.used) { self.sureUsers.contains(where: \.isStarted) } }

        /// What was found of those, as each such query can read the one before it twice.
        private var answers = Answers()
        private struct Answers { var readToItsEnd: Bool?, readAtAll: Bool?, used: Bool? }
        private func answer(_ key: WritableKeyPath<Answers, Bool?>, _ find: () -> Bool) -> Bool {
            if let known = answers[keyPath: key] { return known }
            // For when names that are not clear lead back here.
            answers[keyPath: key] = false
            let found = find()
            answers[keyPath: key] = found
            return found
        }

        /// The steps that ask for this subquery whenever they run: those that
        /// give its value as it is, in a row that is made from nothing and has
        /// no condition. In an expression, or for the rows of a table, it may be
        /// passed over. Before version 17 its value is a `$1`, as a parameter of
        /// the statement is, so there are none. A `WITH` query that is only
        /// read in other subqueries gets no advice, though it may well run.
        private var sureUsers: [Node] {
            var top = self
            while let above = top.parent { top = above }
            func all(in node: Node) -> [Node] {
                let isSure = node.type == "Result" && node.json["One-Time Filter"] == nil && node.json["Filter"] == nil && node.outer == nil
                    && (node.json["Output"] as? [String])?.contains("(\(subplanName)).col1") == true
                return (isSure ? [node] : []) + node.children.flatMap(all)
            }
            return relationship == "InitPlan" ? all(in: top) : []
        }

        /// Whether the first part of an `Append` names this subquery.
        private func isUsedInFirstPart(of append: Node) -> Bool {
            let names = subplanName.matches(of: /^InitPlan \w+|\$\d+/).map { String($0.output) }
            func isNamed(in node: Node) -> Bool { !node.ownNamesRead().isDisjoint(with: names) || node.children.contains(where: isNamed) }
            return append.children.first { $0.relationship == "Member" }.map(isNamed) ?? false
        }

        /// The `WITH` query that a `CTE Scan` reads, or nil where that is not
        /// clear. Since version 19 a second one of the name `x` is `x_1` in the
        /// plan, and its scans still say `x`.
        private var withQueryRead: Node? {
            guard type == "CTE Scan", let name = json["CTE Name"] as? String else { return nil }
            // What it sees, from the scan itself, which has the query inside it where it is all there is.
            var levels: [[Node]] = []
            var level: Node? = self, below: Node?
            while let node = level {
                // A `WITH` query sees only those before it.
                levels.append((below?.isWithQuery == true ? Array(node.children.prefix { $0 !== below }) : node.children).filter(\.isWithQuery))
                (level, below) = (node.parent, node)
            }
            func isNumbered(_ query: Node) -> Bool {
                let rest = query.subplanName.dropFirst("CTE \(name)_".count)
                return query.subplanName.hasPrefix("CTE \(name)_") && !rest.isEmpty && rest.allSatisfy(\.isNumber)
            }
            // One that is numbered can also have been given that name.
            guard let place = levels.firstIndex(where: { $0.contains { $0.subplanName == "CTE \(name)" } }) else {
                let numbered = levels.joined().filter(isNumbered)
                return numbered.count == 1 ? numbered[0] : nil
            }
            // And where the name itself ends in a number, one that has it exactly can be another that was given the number.
            let doubtful = name.contains(/_\d+$/) ? levels[...].joined() : levels[..<place].joined()
            return doubtful.contains(where: isNumbered) ? nil : levels[place].first { $0.subplanName == "CTE \(name)" }
        }
        /// Whether the processes that run it divide its rows. Without that, each reads them all.
        var isParallel: Bool { isPerProcess && (json["Parallel Aware"] as? Bool) == true }
        /// What the planner divides the rows of a parallel step by. The
        /// process that gathers them has less time for it the more the others give.
        var processes: Double {
            var above = parent
            while let node = above {
                if let workers = node.number("Workers Planned") { return workers + max(0, 1 - 0.3 * workers) }
                above = node.parent
            }
            return 1
        }
        /// A version before 14 lists two plans for one subquery, and this is the one that is not run.
        var isLeftOut = false
        /// Whether the step above it may read its rows again from the start, or from a mark, and told it so.
        var rewinds = false
        var isMarked = false
        /// What is not the same in every run, by the names that `namesRead`
        /// finds, and how often each changes in all.
        var changes: [String: Double] = [:]
        /// The same for what has no table's name in it, such as `(count(*))`.
        var changingValues: [String: Double] = [:]
        /// Whether it has a `$0` that is no `InitPlan`'s. So old versions write such a value.
        var readsUnnamedValue = false
        var countTest: QueryPlan.Step.CountTest?
        var isCountUsedElsewhere = false
        /// The part of a count's runs that there are at least. Nil where that is not known.
        var leastCounted: Double?
        /// The subqueries that it runs, which may be listed under another step.
        var uses: [Use] = []

        /// Subqueries that are in its cost, and that the server will not run.
        var chargedForLeftOut: [Node] = []
        var chargedElsewhere = 0.0
        /// Since version 14 the plan does not have the one left out, and its
        /// cost for every row is still in the step's, with no sign of how much it is.
        var hasUnknownCost = false

        /// What one run costs by itself: before its first row, and for the rows.
        var ownStart = 0.0
        var ownRun = 0.0
        /// What it costs with all inside it, for all its runs.
        var spent = 0.0
        /// How what it costs is divided between those inside it and its subqueries.
        var parts: [Part] = []
        /// How often the plan pays for it, which a limit makes less than it
        /// says to run; and, as sums over those that do, the part of its rows
        /// that they pay for, and of the whole.
        var timesPaid = 0.0
        var rowsPaid = 0.0
        var wholePaid = 0.0
        /// What the plan pays for it by itself.
        var paid = 0.0

        init(_ json: [String: Any]) {
            self.json = json
            type = json["Node Type"] as? String ?? ""
            children = (json["Plans"] as? [[String: Any]] ?? []).map(Node.init)
            texts = json.filter { $0.key != "Plans" && $0.key != "Subplan Name" }.flatMap { key, value in
                ((value as? [String]) ?? (value as? String).map { [$0] } ?? []).map { (key, $0) }
            }
            for child in children { child.parent = self }
        }

        func number(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
        var cost: Double { number("Total Cost") ?? 0 }
        /// What it costs before it gives its first row, and after.
        var start: Double { min(number("Startup Cost") ?? 0, cost) }
        var run: Double { cost - start }
        var rows: Double { max(number("Plan Rows") ?? 1, 1) }
        var relationship: String { json["Parent Relationship"] as? String ?? "" }
        var subplanName: String { json["Subplan Name"] as? String ?? "" }
        var isSubquery: Bool { relationship == "SubPlan" }
        /// The steps it takes its rows from, and its `InitPlan`s.
        var inner: [Node] { children.filter { !$0.isSubquery } }
        var outer: Node? { children.first { $0.relationship == "Outer" } }
        /// The table it reads.
        var table: Table? {
            guard let schema = json["Schema"] as? String, let name = json["Relation Name"] as? String else { return nil }
            return Table(schema: schema, name: name)
        }
        /// How many rows an index found for it, before its filter.
        var rowsFound: Double? {
            type == "Bitmap Heap Scan" ? outer.flatMap { $0.type == "Bitmap Index Scan" ? $0.rows : nil } : nil
        }
        /// Whether it puts its rows in a hash, and keeps that. Not one too large for the memory.
        var isHashed: Bool {
            ["Aggregate", "SetOp"].contains(type) && json["Strategy"] as? String == "Hashed" && (number("Planned Partitions") ?? 0) == 0
        }
        /// Whether what it costs before its first row has rows of the steps
        /// inside it. In a join that is work of its own, and a gather starts its processes.
        var takesRowsFirst: Bool {
            ["Sort", "Incremental Sort", "Aggregate", "WindowAgg", "SetOp", "Hash", "Limit", "Bitmap Heap Scan", "BitmapAnd", "BitmapOr"].contains(type)
        }

        /// What those above read of its rows. Some, such as an `Append`, do not
        /// say, and give what the steps inside them do.
        var given: [String] {
            (json["Output"] as? [String]) ?? inner.filter { $0.relationship != "InitPlan" }.flatMap(\.given)
        }

        /// What it gives that is worked out, as a step elsewhere that takes it writes it.
        private var valuesGiven: Set<String> {
            Set(given.filter { $0.wholeMatch(of: /(?:"(?:[^"]|"")+"|[\p{L}\p{N}_$]+)(?:\.(?:"(?:[^"]|"")+"|[\p{L}\p{N}_$]+))*|\(?(?:['\d-]|NULL).*/) == nil }
                .map { $0.hasPrefix("(") && $0.hasSuffix(")") ? $0 : "(\($0))" })
        }

        /// What a loop's inner side can take from this step, or a subquery
        /// from the one that runs it. A grouping's own count has no parentheses there.
        private func valuesFor(subquery: Bool) -> Set<String> {
            guard subquery else { return valuesGiven }
            return inner.reduce(into: type == "Aggregate" ? ["count(*)"] : []) { $0.formUnion($1.valuesGiven) }
        }

        /// Notes that what it takes from `source` is not the same in every run.
        func take(from source: Node, asSubquery: Bool = false, runs: Double) {
            for name in source.tables { changes[name] = runs }
            for value in source.valuesFor(subquery: asSubquery) { changingValues[value] = runs }
        }

        /// Whether it or a step inside it takes a value from `source`.
        func takes(from source: Node, asSubquery: Bool = false) -> Bool {
            !namesRead.isDisjoint(with: source.tables) || source.valuesFor(subquery: asSubquery).contains(where: reads)
        }

        /// Whether a value is read here that no step in here works out.
        func reads(_ value: String) -> Bool {
            if readsUnnamedValue { return true }
            let isNamed = texts.contains { $0.text.contains(value) }
            let bare = value.hasPrefix("(") ? String(value.dropFirst().dropLast()) : value
            let isOwn = ["Aggregate", "WindowAgg"].contains(type) || inner.contains { $0.given.contains { $0.contains(bare) } }
            return (isNamed && !isOwn) || children.contains { $0.reads(value) }
        }

        /// The tables that it and those inside it read, by their names in the statement.
        var tables: Set<String> {
            inner.reduce(into: (json["Alias"] as? String).map { [$0] } ?? []) { $0.formUnion($1.tables) }
        }

        /// What it and those inside it take values from, by what the server
        /// says of them: a table `o` in `(o.total > 5)`, but not in a text that
        /// is quoted there, `(InitPlan 1).col1`, which was `$0` before
        /// PostgreSQL 17 and can have a name since 19, and the rows of a
        /// `WITH` query.
        var namesRead: Set<String> { children.reduce(into: ownNamesRead()) { $0.formUnion($1.namesRead) } }

        func ownNamesRead(without key: String? = nil) -> Set<String> {
            var names: Set<String> = []
            for (_, text) in texts.filter({ $0.key != key }) {
                for match in text.matches(of: /'(?:[^']|'')*'|"((?:[^"]|"")+)"\.|([\p{L}_][\p{L}\p{N}_$]*)\.|(InitPlan \w+|\$\d+)/) {
                    if let quoted = match.output.1 { names.insert(quoted.replacingOccurrences(of: "\"\"", with: "\"")) }
                    if let plain = match.output.2 ?? match.output.3 { names.insert(String(plain)) }
                }
            }
            if let query = json["CTE Name"] as? String { names.insert("\(type == "WorkTable Scan" ? "WorkTable" : "CTE") \(query)") }
            return names
        }

        /// What it says itself of a subquery. Its output and its keys also
        /// have what a step inside it worked out, in parentheses of its own:
        /// `((SubPlan 1))` above a step that gives `(SubPlan 1)`.
        func texts(naming subquery: Node) -> [(key: String, text: String)] {
            let name = subquery.subplanName
            guard !name.isEmpty, type != "Hash" else { return [] }
            let given = inner.flatMap(\.given).filter { Node.says(name, in: $0) }
            return texts.compactMap { key, text in
                guard Node.says(name, in: text), !given.contains(text) else { return nil }
                let own = given.reduce(text) { $0.replacingOccurrences(of: "(\($1))", with: "") }
                return Node.says(name, in: own) ? (key, own) : nil
            }
        }

        /// Whether a text has these words. `SubPlan 1` is not in `SubPlan 10`.
        static func says(_ words: String, in text: String) -> Bool {
            text.ranges(of: words).contains { range in
                range.upperBound == text.endIndex || !(text[range.upperBound].isLetter || text[range.upperBound].isNumber || text[range.upperBound] == "_")
            }
        }
    }

    /// A subquery, as one step runs it.
    private struct Use {
        let subquery: Node
        /// For each run of the step.
        var runs: Double
        /// What the server has in the step's cost for it.
        var charged = 0.0
        /// How much of its rows are read each time.
        let rowsRead: Double
        /// It is made once and read from a hash.
        let isHashed: Bool
        /// Whether the server counts what it costs before its first row only once.
        let startsOnce: Bool
        /// Whether all its runs come before the step's first row.
        let isFirst: Bool

        /// What one run adds to the step's cost.
        var each: Double { (startsOnce ? 0 : subquery.start) + rowsRead * subquery.run }
        var once: Double { startsOnce ? subquery.start : 0 }
    }

    /// What a step pays for one inside it, or for a subquery.
    private struct Part {
        enum Kind { case before, inside, later, subquery }
        let node: Node
        let kind: Kind
        /// For each run of the step.
        let runs: Double
        /// How much of its rows are read when the step runs to its end, and
        /// how much of them before the step gives its first.
        var rowsRead = 1.0
        var readFirst = 0.0
        /// How much of what the server says it costs the step pays.
        var whole = 1.0
        var isFirst = false
    }

    /// The plan of a statement. First it is worked out how often each step
    /// runs, from the top: a subquery comes after every step that runs it. Then
    /// what each costs by itself, from the bottom, and last how much of that
    /// is paid, from the top again.
    private struct Statement {
        private let top: Node
        /// What the server said, where the plan needs it.
        private var aggregates: Set<String>?
        private var tableRows: [Table: Double] = [:]
        /// Each step after those that run it.
        private var order: [Node] = []
        /// The steps that run each subquery.
        private var users: [ObjectIdentifier: [Node]] = [:]

        /// How often the planner takes the second side of a recursive query to run.
        private static let recursions = 10.0
        /// What the server takes to handle a row, by default.
        private static let rowCost = 0.01

        var step: QueryPlan.Step { PostgresPlan.step(top) }

        init(_ json: [String: Any], _ server: Server) throws {
            top = Node(json)
            let all = Self.all(top)
            for node in all { Self.leaveOut(in: node, all) }
            let known = Set(all.flatMap { $0.subplanName.matches(of: /\$\d+/).map { String($0.output) } } + (0..<server.parameters).map { "$\($0 + 1)" })
            for node in all { node.readsUnnamedValue = node.ownNamesRead().contains { $0.hasPrefix("$") && !known.contains($0) } }
            let subqueries = all.filter { $0.isSubquery && !$0.isLeftOut }
            for subquery in subqueries {
                subquery.countTest = PostgresPlan.countTest(of: subquery, in: all)
                var found = all.filter { !$0.texts(naming: subquery).isEmpty }
                // A heap is only checked again for what its index was asked.
                let others = found.filter { node in !node.texts(naming: subquery).allSatisfy { $0.key == "Recheck Cond" } }
                if !others.isEmpty { found = others }
                // One that nothing names is run where it is listed. A join
                // has the cost of what its hash is made with.
                if found.isEmpty, let parent = subquery.parent { found = [parent.type == "Hash" ? parent.parent ?? parent : parent] }
                users[ObjectIdentifier(subquery)] = found
            }
            let shapes = Set(subqueries.contains { $0.countTest != nil } ? subqueries.filter { $0.countTest == nil }.map(PostgresPlan.shape) : [])
            for subquery in subqueries where subquery.countTest != nil { subquery.isCountUsedElsewhere = shapes.contains(PostgresPlan.shape(of: subquery)) }
            let uses = subqueries.flatMap { subquery in users[ObjectIdentifier(subquery)]!.map { ($0, $0.texts(naming: subquery).map(\.key)) } }
            if uses.contains(where: { $0.type == "Aggregate" && $1.contains("Output") }) { aggregates = try server.aggregates() }
            let filtered = Set(uses.compactMap { $1.contains { $0.hasSuffix("Filter") } && $0.rowsFound == nil ? $0.table : nil })
            if !filtered.isEmpty { tableRows = try server.rows(filtered) }
            countRuns(top, subqueries: subqueries)
            var waiting = subqueries
            while !waiting.isEmpty {
                let isCounted = Set(order.map(ObjectIdentifier.init))
                let next = waiting.firstIndex { users[ObjectIdentifier($0)]!.allSatisfy { isCounted.contains(ObjectIdentifier($0)) } } ?? 0
                let subquery = waiting.remove(at: next)
                place(subquery)
                countRuns(subquery, subqueries: subqueries)
            }
            for subquery in subqueries where subquery.countTest != nil {
                guard areRunsKnown(of: subquery, parameters: server.parameters) else { continue }
                subquery.leastCounted = PostgresPlan.leastCounted(subquery, by: users[ObjectIdentifier(subquery)]!)
            }
            for node in order.reversed() { divideCost(of: node) }
            (top.timesPaid, top.rowsPaid, top.wholePaid) = (1, 1, 1)
            for node in order { pay(node) }
        }

        private static func all(_ node: Node) -> [Node] { [node] + node.children.flatMap(all) }

        /// Whether the server knows for how many rows a subquery is run, and
        /// nothing ends that early which its cost does not show.
        private func areRunsKnown(of subquery: Node, parameters: Int) -> Bool {
            users[ObjectIdentifier(subquery)]!.allSatisfy { user in
                guard !user.stopsAtOne, !user.isGuess(parameters: parameters) else { return false }
                var node = user
                while true {
                    // Made for no row at all, or as often as a recursive query goes on.
                    guard node.json["One-Time Filter"] == nil, node.type != "Recursive Union" else { return false }
                    guard let above = node.parent else { return true }
                    if node.isSubquery {
                        for user in users[ObjectIdentifier(node)] ?? [] {
                            for (_, text) in user.texts(naming: node) {
                                let isHashed = Node.says("hashed \(node.subplanName)", in: text)
                                // It is left at its first match, or not run for every row.
                                if !isHashed, text.contains(/\b(?:ANY|ALL|EXISTS|AND|OR|CASE|COALESCE)\b/) { return false }
                            }
                        }
                        return areRunsKnown(of: node, parameters: parameters)
                    }
                    if above.type == "Nested Loop", node.relationship == "Inner", above.outer?.isGuess(parameters: parameters) == true { return false }
                    node = above
                }
            }
        }

        /// Before PostgreSQL 14, an `EXISTS` can have two plans: one that is
        /// run for each row, and one that is made once and kept in a hash. The
        /// server runs the cheaper one for the rows that the step gives.
        private static func leaveOut(in node: Node, _ all: [Node]) {
            for (_, text) in node.texts {
                for match in text.matches(of: /alternatives: (SubPlan \w+) or hashed (SubPlan \w+)/) {
                    guard let each = all.first(where: { $0.subplanName == match.output.1 }),
                        let hashed = all.first(where: { $0.subplanName == match.output.2 })
                    else { continue }
                    let isEachCheaper = (each.start + each.run / each.rows) * node.rows < hashed.cost
                    for left in Self.all(isEachCheaper ? hashed : each) { left.isLeftOut = true }
                    // All versions have only the first in the step's cost.
                    if !isEachCheaper { node.chargedForLeftOut.append(each) }
                }
            }
        }

        // MARK: Runs

        /// For a step whose own runs are known.
        private mutating func countRuns(_ node: Node, subqueries: [Node]) {
            order.append(node)
            // What a gather takes its rows from runs in each of its processes,
            // unless it has only one do it.
            let gathers = node.type.hasPrefix("Gather") && node.json["Single Copy"] as? Bool != true
            // An `InitPlan` comes before the steps that read it.
            for inner in node.inner {
                inner.runs = node.runsInside
                inner.changes = node.changes
                inner.changingValues = node.changingValues
                inner.isPerProcess = inner.relationship != "InitPlan" && (node.isPerProcess || gathers)
                // A step that keeps its rows needs no second reading of those inside it.
                inner.rewinds = node.rewinds && inner.relationship != "InitPlan" && !["Sort", "Materialize"].contains(node.type) && !node.isHashed
                switch (inner.relationship, node.type) {
                case ("Inner", "Nested Loop"):
                    inner.runs *= node.outer?.rows ?? 1
                    if let outer = node.outer {
                        inner.take(from: outer, runs: inner.runs)
                        inner.rewinds = !inner.takes(from: outer)
                    }
                case ("Inner", "Merge Join"): inner.isMarked = node.json["Inner Unique"] as? Bool != true
                case ("Inner", "Recursive Union"):
                    inner.runs *= Self.recursions
                    inner.changes["WorkTable \(node.subplanName.replacing(#/^CTE /#, with: ""))"] = inner.runs
                default: break
                }
                // An `InitPlan` too is run once, and its result kept, until
                // something that it reads changes.
                if inner.relationship == "InitPlan" || (keepsRows(inner) && !(inner.type == "Memoize" && node.type == "Nested Loop")) {
                    inner.runs = timesFilled(inner)
                }
                inner.runsInside = inner.runs
                if inner.relationship == "InitPlan" {
                    for match in inner.subplanName.matches(of: /^(?:InitPlan \w+|CTE .*)|\$\d+/) { node.changes[String(match.output)] = inner.runs }
                }
            }
            countUses(of: subqueries.filter { users[ObjectIdentifier($0)]!.contains { $0 === node } }, by: node)
            for inner in node.inner { countRuns(inner, subqueries: subqueries) }
        }

        /// Whether a step gives its rows again without those inside it, as
        /// long as nothing that they read has changed. A sort and a
        /// materialization do that only where they were told they would be
        /// read again, which a subquery that takes a value from its query is not.
        private func keepsRows(_ node: Node) -> Bool {
            switch node.type {
            case "Hash", "Memoize": true
            case "Materialize": node.rewinds
            case "Sort": node.rewinds || node.isMarked
            default: node.isHashed
            }
        }

        /// How often a step that keeps its rows has to get them anew: each time
        /// that something it reads changes. The plan does not say so.
        private func timesFilled(_ node: Node) -> Double { timesFilled(node, for: node, runs: node.runs) }

        /// The same, where `reader` knows what changes and how often.
        private func timesFilled(_ node: Node, for reader: Node, runs: Double) -> Double {
            guard runs > 1 else { return runs }
            // A filter on groups is checked each time, and the groups are kept.
            let names = node.children.reduce(into: node.ownNamesRead(without: node.isHashed ? "Filter" : nil)) { $0.formUnion($1.namesRead) }
            let changes = names.compactMap { reader.changes[$0] } + reader.changingValues.filter { node.reads($0.key) }.map(\.value)
            return min(changes.max() ?? 1, runs)
        }

        /// How often a `Memoize` has to get rows that it does not have. The
        /// plan does not say, but the loop's cost has each time in it, beside
        /// `others`: its `InitPlan`s and the subqueries that it runs.
        private func lookupsMissed(_ memoize: Node, in loop: Node, others: Double) -> Double {
            guard let outer = loop.outer, let inside = memoize.inner.first, inside.cost > 0 else { return loop.runsInside }
            let handling = Self.rowCost * loop.rows + max(memoize.cost - inside.cost, 0) * outer.rows
            let missed = ((loop.cost - outer.cost - handling - others) / inside.cost).rounded()
            return loop.runsInside * min(max(missed, 1), outer.rows)
        }

        /// Counts a subquery for all the steps that run it.
        private func place(_ subquery: Node) {
            let users = users[ObjectIdentifier(subquery)]!
            let uses = users.map { user in user.uses.first { $0.subquery === subquery } }
            subquery.runs = zip(users, uses).reduce(0) { $0 + $1.0.runs * ($1.1?.runs ?? 1) }
            subquery.isPerProcess = users.contains(where: \.isPerProcess)
            for user in users {
                subquery.changes.merge(user.changes) { max($0, $1) }
                subquery.changingValues.merge(user.changingValues) { max($0, $1) }
                subquery.take(from: user, asSubquery: true, runs: subquery.runs)
            }
            subquery.rewinds = !users.contains { subquery.takes(from: $0, asSubquery: true) }
            if uses.contains(where: { $0?.isHashed == true }) {
                // Its hash is made, and only looked into after that. Each step
                // makes its own, such as the scans of a table's partitions.
                subquery.timesRead = subquery.runs
                subquery.runs = users.reduce(0) { $0 + timesFilled(subquery, for: $1, runs: $1.runs) }
                subquery.runsInside = subquery.runs
            } else {
                // It is read each time, but made only when something changes.
                subquery.runsInside = keepsRows(subquery) ? timesFilled(subquery) : subquery.runs
            }
        }

        /// What one run of a step has in its cost for a step inside it, by the server's account.
        private func charged(_ inner: Node, in node: Node) -> Double {
            if inner.type == "Memoize", let inside = inner.inner.first {
                return (inside.cost * inner.runsInside + max(inner.cost - inside.cost, 0) * inner.runs) / node.runsInside
            }
            return inner.cost * max(inner.runs / node.runsInside, 1)
        }

        /// How often a step runs its subqueries each time it runs itself, and
        /// how often a loop's `Memoize` gets rows anew. Both can only be found
        /// from the cost, where that has each time in it, so what is known is
        /// taken off first.
        private func countUses(of subqueries: [Node], by node: Node) {
            var counts = subqueries.map { ($0, count(of: $0, in: node)) }
            // The server has these in the cost, and does not run them.
            counts += node.chargedForLeftOut.map { ($0, count(of: $0, in: node)) }
            var uses = counts.map { subquery, count in
                let name = subquery.subplanName, texts = node.texts(naming: subquery), keys = Set(texts.map(\.key))
                let isHashed = texts.contains { Node.says("hashed \(name)", in: $0.text) }
                let isFirst = isHashed || !keys.isDisjoint(with: ["One-Time Filter", "Function Call", "Table Function Call"])
                    || (node.type == "Aggregate" && node.json["Strategy"] as? String != "Sorted")
                let startsOnce = ["Materialize", "Sort", "Function Scan", "Table Function Scan", "CTE Scan"].contains(subquery.type)
                    && !subquery.takes(from: node, asSubquery: true)
                var use = Use(
                    subquery: subquery, runs: count.lowerBound, rowsRead: rowsRead(of: subquery, in: node), isHashed: isHashed,
                    startsOnce: startsOnce, isFirst: isFirst)
                // Of two plans for one, only the first is in the cost.
                let isSecond = texts.contains { $0.text.contains("or hashed \(name)") }
                // One that is in the step's cost is there before the first row.
                let isLeftOut = isHashed && !isSecond && node.number("Startup Cost") != nil && node.start < subquery.cost * 0.99
                if isLeftOut { node.hasUnknownCost = true }
                use.charged = isSecond || isLeftOut ? 0 : use.once + use.runs * use.each
                return use
            }
            let steps = node.inner.filter { !($0.type == "Memoize" && node.type == "Nested Loop") }
            if let memoize = node.inner.first(where: { $0.type == "Memoize" }), node.type == "Nested Loop" {
                let others = steps.filter { $0.relationship == "InitPlan" }.reduce(0) { $0 + charged($1, in: node) }
                memoize.runsInside = lookupsMissed(memoize, in: node, others: others + uses.reduce(0) { $0 + $1.charged })
            }
            let open = uses.indices.filter { counts[$0].1.lowerBound < counts[$0].1.upperBound }
            let known = node.inner.reduce(0) { $0 + charged($1, in: node) }
                + uses.indices.reduce(0) { $0 + (open.contains($1) ? uses[$1].once : uses[$1].charged) }
            // Each time is for a row, which costs something by itself.
            let each = open.reduce(Self.rowCost) { $0 + uses[$1].each }
            let times = max(((node.cost - known) / each).rounded(.down), 0)
            for index in open {
                let range = counts[index].1
                uses[index].runs = min(max(times, range.lowerBound), range.upperBound)
                uses[index].charged = uses[index].once + uses[index].runs * uses[index].each
            }
            node.uses = Array(uses.prefix(subqueries.count))
            node.chargedElsewhere = uses.dropFirst(subqueries.count).reduce(0) { $0 + $1.charged }
        }

        /// How often a step runs a subquery in each run: the least and the
        /// most, which are the same where that is known.
        private func count(of subquery: Node, in node: Node) -> ClosedRange<Double> {
            func known(_ runs: Double) -> ClosedRange<Double> { runs...runs }
            let name = subquery.subplanName, texts = node.texts(naming: subquery), keys = Set(texts.map(\.key))
            if texts.contains(where: { Node.says("hashed \(name)", in: $0.text) }) || keys.contains("One-Time Filter") { return known(1) }
            if node.type == "Aggregate" {
                // For each group, but inside `sum(…)` for each row that goes in.
                let isArgument = texts.contains { $0.key == "Output" && isInAggregate(name, in: $0.text) }
                return known(isArgument ? max(node.outer?.rows ?? 1, node.rows) : node.rows)
            }
            // What a function is called with is worked out for each row that goes in.
            if node.type == "ProjectSet" { return known(node.outer?.rows ?? 1) }
            // A hash join runs it for each row of its side, and again for those that may match.
            if keys.contains("Hash Cond") {
                let side = subquery.parent?.type == "Hash" ? subquery.parent?.inner.first : node.outer
                return (side?.rows ?? node.rows)...(.infinity)
            }
            // A filter runs them for the rows it turns down too, which are no more than the table has.
            if keys.contains(where: { $0.hasSuffix("Filter") || $0 == "Merge Cond" }) {
                let most = node.rowsFound ?? node.table.flatMap { tableRows[$0] }
                return node.rows...max(most ?? .infinity, node.rows)
            }
            // A scan asks these once, before it starts.
            let asked: Set = ["Index Cond", "Recheck Cond", "Order By", "TID Cond", "Function Call", "Table Function Call"]
            if !keys.isEmpty, keys.isSubset(of: asked) { return known(1) }
            return known(node.rows)
        }

        /// Whether a subquery is in what an aggregate is called with, such as
        /// `sum((SubPlan 1))`, and not only beside one. What is not known
        /// to be an aggregate or not, by its name, counts as one.
        private func isInAggregate(_ name: String, in text: String) -> Bool {
            guard let range = text.ranges(of: "(\(name)").first(where: { Node.says(name, in: String(text[$0.lowerBound...].prefix(name.count + 2))) })
            else { return false }
            let before = text[..<range.lowerBound]
            var open: [String] = []
            for match in before.matches(of: /'(?:[^']|'')*'|((?:"(?:[^"]|"")+"|[\p{L}\p{N}_$]+)? ?)\(|(\))/) {
                if match.output.2 != nil { _ = open.popLast() } else if let word = match.output.1 {
                    open.append(word + "(" + text[match.range.upperBound...].prefix(6))
                }
            }
            return open.contains { call in
                // `FILTER (WHERE …)` and `WITHIN GROUP (ORDER BY …)`.
                if call.hasPrefix("FILTER (WHERE") || call.hasPrefix("GROUP (ORDER ") { return true }
                guard let called = call.prefixMatch(of: /"((?:[^"]|"")+)"|([\p{Ll}_][\p{L}\p{N}_$]*)\(/) else { return false }
                let function = called.output.1.map { $0.replacingOccurrences(of: "\"\"", with: "\"") } ?? called.output.2.map(String.init) ?? ""
                return aggregates?.contains(function) ?? true
            }
        }

        /// How much of a subquery's rows are read each time, as the planner has
        /// it: one for `EXISTS`, and half of them for `ANY` and `ALL`.
        private func rowsRead(of subquery: Node, in node: Node) -> Double {
            let name = subquery.subplanName
            guard !name.isEmpty else { return 1 }
            let texts = node.texts(naming: subquery).map(\.text)
            if texts.contains(where: { Node.says("EXISTS(\(name)", in: $0) || Node.says("(alternatives: \(name)", in: $0) }) { return 1 / subquery.rows }
            // `(ANY (c.id = (SubPlan 1).col1))`. Before PostgreSQL 17 it does not say.
            return texts.contains { $0.contains("(\(name)).col") && $0.contains(/\b(?:ANY|ALL) \(/) } ? 0.5 : 1
        }

        // MARK: Cost

        /// Divides what a step costs between itself and those inside it.
        ///
        /// What is made before the step's first row, such as an `InitPlan`, is
        /// paid whole. A limit stops the other steps inside it early, so they
        /// say more than it pays: what they do before their own first row is
        /// whole too, and their rows share what is left. A loop's later runs
        /// find pages already read, and give way as a whole. The server also
        /// counts what is kept from one run to the next again in each. That is
        /// not work, and is in no step's cost.
        private func divideCost(of node: Node) {
            let initPlans = node.inner.filter { $0.relationship == "InitPlan" }, steps = node.inner.filter { $0.relationship != "InitPlan" }
            func isRunAgain(_ inner: Node) -> Bool { inner.runs > node.runsInside }
            let single = steps.filter { !isRunAgain($0) }, repeated = steps.filter(isRunAgain)
            let singleUses = node.uses.filter { $0.isHashed || $0.runs <= 1 }, repeatedUses = node.uses.filter { !($0.isHashed || $0.runs <= 1) }

            let cost = max(node.cost - node.chargedElsewhere, 0)
            let before = initPlans.reduce(0) { $0 + charged($1, in: node) }
            let beforeShare = before > cost ? cost / before : 1
            let room = max(cost - before, 0)
            let once = single.reduce(0) { $0 + charged($1, in: node) } + singleUses.reduce(0) { $0 + $1.charged }
            let starts = single.reduce(0) { $0 + $1.start } + singleUses.reduce(0) { $0 + ($1.isHashed ? $1.charged : $1.runs * $1.subquery.start) }
            var onceShare = 1.0, rowsRead = 1.0
            if once > room { if starts < room { rowsRead = (room - starts) / (once - starts) } else { onceShare = room / once } }

            let left = max(room - once, 0)
            let again = repeated.reduce(0) { $0 + charged($1, in: node) } + repeatedUses.reduce(0) { $0 + $1.charged }
            // Without what they keep: a loop leaves that out of its later runs itself.
            let spentAgain = (repeated.reduce(0) { $0 + $1.spent } + repeatedUses.reduce(0) { $0 + spent(for: $1, by: node) }) / node.runsInside
            var own = 0.0, againShare = 1.0
            if node.hasUnknownCost {
                own = 0
            } else if again <= left {
                own = left - again
            } else if spentAgain <= left {
                own = left - spentAgain
            } else {
                againShare = left / spentAgain
            }

            // How much of the steps' rows it takes before it gives its first.
            let startLeft = node.start - before - steps.reduce(0) { $0 + $1.start }, run = single.reduce(0) { $0 + $1.run }
            let readFirst = node.takesRowsFirst && run > 0 ? min(max(startLeft / run, 0), 1) : 0
            let firstUses = node.uses.filter(\.isFirst).reduce(0) { $0 + $1.charged }
            node.ownStart = min(max(startLeft - readFirst * run - firstUses, 0), own)
            node.ownRun = own - node.ownStart

            func part(_ inner: Node, _ kind: Part.Kind) -> Part { Part(node: inner, kind: kind, runs: inner.runs / node.runsInside) }
            node.parts = initPlans.map {
                var part = part($0, .before)
                part.whole = beforeShare
                return part
            }
            node.parts += steps.enumerated().map { place, inner in
                // An `Append` starts a step after it is done with the one before.
                var part = part(inner, place > 0 && node.type == "Append" ? .later : .inside)
                if isRunAgain(inner) { part.whole = againShare } else {
                    (part.rowsRead, part.readFirst, part.whole) = (rowsRead, min(readFirst, rowsRead), onceShare)
                }
                return part
            }
            node.parts += node.uses.map { use in
                let isSingle = use.isHashed || use.runs <= 1
                return Part(
                    node: use.subquery, kind: .subquery, runs: use.runs, rowsRead: use.isHashed ? 1 : use.rowsRead * (isSingle ? rowsRead : 1),
                    whole: isSingle ? onceShare : againShare, isFirst: use.isFirst)
            }

            node.spent = node.runsInside * node.ownStart + node.runs * node.ownRun
            for part in node.parts where part.kind != .subquery {
                let paid = part.node.cost > 0 ? (part.node.start + part.rowsRead * part.node.run) / part.node.cost : 1
                node.spent += part.node.spent * part.whole * paid
            }
            for use in node.uses { node.spent += spent(for: use, by: node) * (use.isHashed || use.runs <= 1 ? onceShare : againShare) }
        }

        /// What a step's subquery costs in all its runs for the step.
        private func spent(for use: Use, by node: Node) -> Double {
            let subquery = use.subquery, share = node.runs * use.runs / max(subquery.reads, 1)
            // What is kept is made whole, and only the reading of it is less.
            let isKept = subquery.runsInside < subquery.reads
            let paid = isKept || subquery.cost == 0 ? 1 : (subquery.start + use.rowsRead * subquery.run) / subquery.cost
            return subquery.spent * share * paid
        }

        /// Works out what is paid for a step, and passes on to those inside it how much of them is.
        private func pay(_ node: Node) {
            guard node.timesPaid > 0 else { return }
            let whole = node.wholePaid / node.timesPaid, rows = node.rowsPaid / node.timesPaid
            // What is kept is made once at least, if it is at all.
            func atLeastOnce(_ share: Double, of times: Double) -> Double { share < 1 ? min(times, max(1, share * times)) : times }
            let filled = atLeastOnce(node.runsInside / node.reads, of: node.timesPaid)
            let isKept = filled < node.timesPaid
            let read = node.timesRead == nil ? node.timesPaid * rows : filled
            node.paid = whole * (filled * node.ownStart + read * node.ownRun)
            let inside = isKept ? 1 : rows
            for part in node.parts {
                var times = filled, rowsRead = part.rowsRead
                switch part.kind {
                case .before: times = atLeastOnce(part.runs, of: filled)
                case .later: times = filled * inside
                case .subquery: times = filled * part.runs * (part.isFirst ? 1 : inside)
                case .inside where part.runs > 1:
                    // The first run starts before the step gives a row, and the others come with its rows.
                    times = filled * (1 + (part.runs - 1) * inside)
                    rowsRead = part.runs * inside / (1 + (part.runs - 1) * inside)
                case .inside:
                    times = atLeastOnce(part.runs, of: filled)
                    if times == filled { rowsRead = part.readFirst + (part.rowsRead - part.readFirst) * inside }
                }
                part.node.timesPaid += times
                part.node.rowsPaid += times * rowsRead
                part.node.wholePaid += times * whole * part.whole
            }
        }
    }

    private static func role(_ name: String, _ node: [String: Any]) -> QueryPlan.Step.Role {
        switch name {
        case "Seq Scan", "Sample Scan": .scan
        // Without a condition, or an order by distance, it reads the whole index.
        case "Index Scan", "Index Only Scan", "Bitmap Index Scan":
            node["Index Cond"] == nil && node["Order By"] == nil ? .scan : .indexLookup
        // The rows that the bitmap index scans inside it found.
        case "Bitmap Heap Scan": .indexLookup
        case "Nested Loop", "Hash Join", "Merge Join": .join
        case "Sort", "Incremental Sort": .sort
        case "Aggregate", "Group": .aggregate
        default: .other
        }
    }

    /// Nil for what is off, which most nodes say of several things.
    private static func text(_ value: Any) -> String? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return number.stringValue }
            return number.boolValue ? "yes" : nil
        }
        if let text = value as? String { return text }
        if let list = value as? [String] { return list.joined(separator: ", ") }
        return (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) }
    }
}
