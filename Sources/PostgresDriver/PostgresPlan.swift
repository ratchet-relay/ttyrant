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
        let steps = try PostgresPlan.steps(fromJSON: text ?? "")
        guard !steps.isEmpty else { throw Self.ownError("Only a statement that reads or changes rows has a plan.") }
        return QueryPlan(steps: steps, dependsOnValues: isMadeForNulls && PostgresPlan.leavesPartitionsOut(steps))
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

    /// Empty for a statement that has no plan.
    static func steps(fromJSON text: String) throws -> [QueryPlan.Step] {
        guard let statements = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any] else {
            throw DatabaseError(kind: .query, message: "The server's plan could not be read.")
        }
        // More than one where a rule rewrites the statement.
        return statements.compactMap { (($0 as? [String: Any])?["Plan"] as? [String: Any]).map { step($0, timesRun: 1) } }
            .map { withOwnCosts($0, cost: costOfAllRuns($0) ?? 0) }
    }

    private static func costOfAllRuns(_ step: QueryPlan.Step) -> Double? { step.cost.map { $0 * (step.timesRun ?? 1) } }

    /// Divides what a step says it costs, `cost`, between it and the steps
    /// inside it, of which this plan pays the part `paid`. Those can say more than that: a limit stops them
    /// early, and a loop's later runs find pages already read. They then
    /// share what there is, the ones that the step runs again giving way first.
    private static func withOwnCosts(_ step: QueryPlan.Step, cost: Double, paid: Double = 1) -> QueryPlan.Step {
        var step = step
        let costs = step.steps.map { costOfAllRuns($0) ?? 0 }
        let isRunAgain = step.steps.map { ($0.timesRun ?? 1) > (step.timesRun ?? 1) }
        let once = zip(costs, isRunAgain).reduce(0) { $0 + ($1.1 ? 0 : $1.0) }
        let again = costs.reduce(0, +) - once
        let onceShare = once > cost ? cost / once : 1
        let left = max(cost - once, 0)
        let againShare = again > left ? left / again : 1
        if step.cost != nil { step.ownCost = max(left - again, 0) * paid }
        step.steps = step.steps.indices.map { index in
            withOwnCosts(step.steps[index], cost: costs[index], paid: paid * (isRunAgain[index] ? againShare : onceShare))
        }
        return step
    }

    /// What has a field of its own in a step.
    private static let ownKeys: Set = [
        "Node Type", "Relation Name", "Schema", "Index Name", "Total Cost", "Plan Rows", "Plans",
    ]

    /// What keeps the rows of its first run, so that a later run costs far
    /// less than its cost says.
    private static let keepsRows: Set = ["Materialize", "Memoize", "Hash"]

    /// What runs the steps inside it again for each of its rows.
    private struct Loop {
        /// The names its rows' tables have in the statement.
        var tables: Set<String>
        /// How often what is inside it runs, in all.
        var timesRun: Double
    }

    /// A loop runs its inner side once for each row of its outer side, and
    /// the server gives that side, and all inside it, the cost of one run.
    private static func step(_ node: [String: Any], timesRun: Double, loops: [Loop] = [], isPerProcess: Bool = false) -> QueryPlan.Step {
        let name = node["Node Type"] as? String ?? ""
        let inside = node["Plans"] as? [[String: Any]] ?? []
        let outer = inside.first { $0["Parent Relationship"] as? String == "Outer" }
        let outerRows = (outer?["Plan Rows"] as? NSNumber)?.doubleValue
        func step(inside inner: [String: Any]) -> QueryPlan.Step {
            let relationship = inner["Parent Relationship"] as? String
            var times = timesRun, loops = loops
            if relationship == "SubPlan" {
                times *= runs(ofSubquery: inner, in: node)
                let others = inside.filter { $0["Subplan Name"] as? String != inner["Subplan Name"] as? String }
                loops.append(Loop(tables: others.reduce(tables(in: node, deep: false)) { $0.union(tables(in: $1)) }, timesRun: times))
            } else if name == "Nested Loop", relationship == "Inner", let outer, let outerRows {
                times *= max(outerRows, 1)
                loops.append(Loop(tables: tables(in: outer), timesRun: times))
            }
            // An `InitPlan` too is run once, and its result kept.
            let type = inner["Node Type"] as? String ?? ""
            if times > 1, relationship == "InitPlan" || keepsRows.contains(type) {
                times = min(times, type == "Memoize" ? 1 : timesFilled(inner, in: loops))
            }
            // What a gather takes its rows from runs in each of its processes,
            // unless it has only one do it.
            let gathers = name.hasPrefix("Gather") && node["Single Copy"] as? Bool != true
            return self.step(
                inner, timesRun: times, loops: loops, isPerProcess: relationship != "InitPlan" && (isPerProcess || gathers))
        }
        return QueryPlan.Step(
            role(name, node), name: name, table: node["Relation Name"] as? String, schema: node["Schema"] as? String,
            index: node["Index Name"] as? String, cost: (node["Total Cost"] as? NSNumber)?.doubleValue,
            rowCount: (node["Plan Rows"] as? NSNumber)?.doubleValue, timesRun: timesRun > 1 ? timesRun : nil,
            totalRows: (node["Plan Rows"] as? NSNumber).map { $0.doubleValue * timesRun }, isPerProcess: isPerProcess,
            details: node.filter { !ownKeys.contains($0.key) }.sorted { $0.key < $1.key }.compactMap { key, value in
                self.text(value).map { .init(key, $0) }
            },
            steps: inside.map(step(inside:)))
    }

    /// How often a step that keeps its rows has to get them anew: for each
    /// row of the innermost loop that it takes a value from. The plan does
    /// not say so, but a condition in it then names a table of that loop.
    private static func timesFilled(_ node: [String: Any], in loops: [Loop]) -> Double {
        let named = tablesNamed(in: node)
        return loops.last { !$0.tables.isDisjoint(with: named) }?.timesRun ?? 1
    }

    /// The tables that a step and those inside it read, by their names in the statement.
    private static func tables(in node: [String: Any], deep: Bool = true) -> Set<String> {
        var names: Set<String> = []
        if let name = node["Alias"] as? String { names.insert(name) }
        guard deep else { return names }
        return (node["Plans"] as? [[String: Any]] ?? []).reduce(into: names) { $0.formUnion(tables(in: $1)) }
    }

    /// What is before a dot in what the server says of a step and those
    /// inside it: `o` in `(o.total > 5)`. Not in a text that is quoted there.
    private static func tablesNamed(in node: [String: Any]) -> Set<String> {
        var names: Set<String> = []
        for (key, value) in node where key != "Plans" {
            for text in (value as? [String]) ?? (value as? String).map({ [$0] }) ?? [] {
                for match in text.matches(of: /'(?:[^']|'')*'|"((?:[^"]|"")+)"\.|([\p{L}_][\p{L}\p{N}_$]*)\./) {
                    if let quoted = match.output.1 { names.insert(quoted.replacingOccurrences(of: "\"\"", with: "\"")) }
                    if let plain = match.output.2 { names.insert(String(plain)) }
                }
            }
        }
        return (node["Plans"] as? [[String: Any]] ?? []).reduce(into: names) { $0.formUnion(tablesNamed(in: $1)) }
    }

    /// How often a step runs a subquery each time it runs itself: once for a
    /// row, unless the subquery's rows are kept in a hash.
    private static func runs(ofSubquery inner: [String: Any], in node: [String: Any]) -> Double {
        let name = inner["Subplan Name"] as? String ?? ""
        func says(_ words: String, _ text: String) -> Bool {
            // `SubPlan 1` is not `SubPlan 10`.
            text.ranges(of: words).contains { $0.upperBound == text.endIndex || !text[$0.upperBound].isNumber }
        }
        let texts = node.filter { $0.key != "Plans" }.values.flatMap { ($0 as? [String]) ?? ($0 as? String).map { [$0] } ?? [] }
        guard !name.isEmpty, !texts.contains(where: { says("hashed \(name)", $0) }) else { return 1 }
        // A filter runs it for the rows it turns down too. The plan does not
        // count those, but the step's cost has every run in it.
        if let filter = node["Filter"] as? String, says(name, filter),
            let cost = (node["Total Cost"] as? NSNumber)?.doubleValue, let one = (inner["Total Cost"] as? NSNumber)?.doubleValue, one > 0 {
            let others = (node["Plans"] as? [[String: Any]] ?? []).filter { $0["Subplan Name"] as? String != name }
                .reduce(0) { $0 + (($1["Total Cost"] as? NSNumber)?.doubleValue ?? 0) }
            return max(((cost - others) / one).rounded(.down), 1)
        }
        return max((node["Plan Rows"] as? NSNumber)?.doubleValue ?? 1, 1)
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
