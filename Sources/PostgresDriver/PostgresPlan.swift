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
        return statements.compactMap { (($0 as? [String: Any])?["Plan"] as? [String: Any]).map { Statement($0).step } }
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
            timesRun: node.runs > 1 ? node.runs : nil, ownCost: node.number("Total Cost").map { _ in node.ownCost * node.partPaid },
            totalRows: rowCount.map { $0 * node.runs }, isPerProcess: node.isPerProcess,
            details: json.filter { !ownKeys.contains($0.key) }.sorted { $0.key < $1.key }.compactMap { key, value in
                text(value).map { .init(key, $0) }
            },
            steps: node.children.map(step))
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
        var isPerProcess = false
        /// What is not the same in every run, by the names that `namesRead`
        /// finds, and how often each changes in all.
        var changes: [String: Double] = [:]
        /// The subqueries that it runs, which may be listed under another step.
        var uses: [Use] = []
        /// What it costs by itself, and with all inside it, for all its runs.
        var ownCost = 0.0
        var spent = 0.0
        /// How much of that the plan pays.
        var partPaid = 0.0
        /// The parts of `spent` that are of its children and of its subqueries.
        var shares: [(node: Node, share: Double)] = []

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
        var rows: Double { max(number("Plan Rows") ?? 1, 1) }
        var relationship: String { json["Parent Relationship"] as? String ?? "" }
        var subplanName: String { json["Subplan Name"] as? String ?? "" }
        var isSubquery: Bool { relationship == "SubPlan" }
        /// The steps it takes its rows from, and its `InitPlan`s.
        var inner: [Node] { children.filter { !$0.isSubquery } }
        var outer: Node? { children.first { $0.relationship == "Outer" } }

        func add(_ names: Set<String>, runs: Double) { for name in names { changes[name] = runs } }

        /// The tables that it and those inside it read, by their names in the statement.
        var tables: Set<String> {
            inner.reduce(into: (json["Alias"] as? String).map { [$0] } ?? []) { $0.formUnion($1.tables) }
        }

        /// What it and those inside it take values from, by what the server
        /// says of them: a table `o` in `(o.total > 5)`, but not in a text that
        /// is quoted there, `(InitPlan 1).col1`, which was `$0` before
        /// PostgreSQL 17 and can have a name since 19, and the rows of a
        /// `WITH` query.
        var namesRead: Set<String> {
            var names: Set<String> = []
            for (_, text) in texts {
                for match in text.matches(of: /'(?:[^']|'')*'|"((?:[^"]|"")+)"\.|([\p{L}_][\p{L}\p{N}_$]*)\.|(InitPlan \w+|\$\d+)/) {
                    if let quoted = match.output.1 { names.insert(quoted.replacingOccurrences(of: "\"\"", with: "\"")) }
                    if let plain = match.output.2 ?? match.output.3 { names.insert(String(plain)) }
                }
            }
            if let query = json["CTE Name"] as? String { names.insert("\(type == "WorkTable Scan" ? "WorkTable" : "CTE") \(query)") }
            return children.reduce(into: names) { $0.formUnion($1.namesRead) }
        }

        /// What it says itself of a subquery. Its output and its keys also
        /// have what a step inside it worked out, in parentheses of its own:
        /// `((SubPlan 1))` above a step that gives `(SubPlan 1)`.
        func texts(naming subquery: Node) -> [(key: String, text: String)] {
            let name = subquery.subplanName
            guard !name.isEmpty, type != "Hash" else { return [] }
            let given = inner.flatMap(\.texts).filter { $0.key == "Output" && Node.says(name, in: $0.text) }.map(\.text)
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
        var charged: Double
        /// How much of its rows are read each time.
        let partRead: Double
    }

    /// The plan of a statement. First it is worked out how often each step
    /// runs, from the top: a subquery comes after every step that runs it. Then
    /// what each costs by itself, from the bottom, and last how much of that
    /// is paid, from the top again.
    private struct Statement {
        private let top: Node
        /// Each step after those that run it.
        private var order: [Node] = []
        /// The steps that run each subquery.
        private var users: [ObjectIdentifier: [Node]] = [:]

        /// What keeps the rows of its first run, so that a later run costs far
        /// less than its cost says.
        private static let keepsRows: Set = ["Materialize", "Memoize", "Hash"]
        /// How often the planner takes the second side of a recursive query to run.
        private static let recursions = 10.0
        /// What the server takes to handle a row, by default.
        private static let rowCost = 0.01

        var step: QueryPlan.Step { PostgresPlan.step(top) }

        init(_ json: [String: Any]) {
            top = Node(json)
            let all = Self.all(top)
            var waiting = all.filter(\.isSubquery)
            for subquery in waiting {
                var found = all.filter { !$0.texts(naming: subquery).isEmpty }
                // A heap is only checked again for what its index was asked.
                let others = found.filter { node in !node.texts(naming: subquery).allSatisfy { $0.key == "Recheck Cond" } }
                if !others.isEmpty { found = others }
                // One that nothing names is run where it is listed. A join
                // has the cost of what its hash is made with.
                if found.isEmpty, let parent = subquery.parent { found = [parent.type == "Hash" ? parent.parent ?? parent : parent] }
                users[ObjectIdentifier(subquery)] = found
            }
            countRuns(top, subqueries: waiting)
            while !waiting.isEmpty {
                let isCounted = Set(order.map(ObjectIdentifier.init))
                let next = waiting.firstIndex { users[ObjectIdentifier($0)]!.allSatisfy { isCounted.contains(ObjectIdentifier($0)) } } ?? 0
                let subquery = waiting.remove(at: next)
                place(subquery)
                countRuns(subquery, subqueries: all.filter(\.isSubquery))
            }
            for node in order.reversed() { divideCost(of: node) }
            top.partPaid = 1
            for node in order { for (inner, share) in node.shares { inner.partPaid += node.partPaid * share } }
        }

        private static func all(_ node: Node) -> [Node] { [node] + node.children.flatMap(all) }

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
                inner.isPerProcess = inner.relationship != "InitPlan" && (node.isPerProcess || gathers)
                switch (inner.relationship, node.type) {
                case ("Inner", "Nested Loop"):
                    inner.runs *= node.outer?.rows ?? 1
                    inner.add(node.outer?.tables ?? [], runs: inner.runs)
                case ("Inner", "Recursive Union"):
                    inner.runs *= Self.recursions
                    inner.add(["WorkTable \(node.subplanName.replacing(#/^CTE /#, with: ""))"], runs: inner.runs)
                default: break
                }
                if inner.type == "Memoize", node.type == "Nested Loop" {
                    inner.runsInside = lookupsMissed(inner, in: node)
                } else {
                    // An `InitPlan` too is run once, and its result kept, until
                    // something that it reads changes.
                    if inner.relationship == "InitPlan" || Self.keepsRows.contains(inner.type) { inner.runs = timesFilled(inner) }
                    inner.runsInside = inner.runs
                }
                if inner.relationship == "InitPlan" {
                    for match in inner.subplanName.matches(of: /^(?:InitPlan \w+|CTE .*)|\$\d+/) { node.changes[String(match.output)] = inner.runs }
                }
            }
            let used = subqueries.filter { users[ObjectIdentifier($0)]!.contains { $0 === node } }
            if !used.isEmpty { node.uses = uses(of: used, by: node) }
            for inner in node.inner { countRuns(inner, subqueries: subqueries) }
        }

        /// How often a step that keeps its rows has to get them anew: each time
        /// that something it reads changes. The plan does not say so.
        private func timesFilled(_ node: Node) -> Double {
            guard node.runs > 1 else { return node.runs }
            return min(node.namesRead.compactMap { node.changes[$0] }.max() ?? 1, node.runs)
        }

        /// How often a `Memoize` has to get rows that it does not have. The
        /// plan does not say, but the loop's cost has each time in it.
        private func lookupsMissed(_ memoize: Node, in loop: Node) -> Double {
            guard let outer = loop.outer, let inside = memoize.inner.first, inside.cost > 0 else { return loop.runsInside }
            let handling = Self.rowCost * loop.rows + max(memoize.cost - inside.cost, 0) * outer.rows
            let missed = ((loop.cost - outer.cost - handling) / inside.cost).rounded()
            return loop.runsInside * min(max(missed, 1), outer.rows)
        }

        /// Counts a subquery for all the steps that run it.
        private func place(_ subquery: Node) {
            let users = users[ObjectIdentifier(subquery)]!
            subquery.runs = users.reduce(0) { sum, user in sum + user.runs * (user.uses.first { $0.subquery === subquery }?.runs ?? 1) }
            subquery.isPerProcess = users.contains(where: \.isPerProcess)
            for user in users {
                subquery.changes.merge(user.changes) { max($0, $1) }
                subquery.add(user.tables, runs: subquery.runs)
            }
            // It is read each time, but made only when something changes.
            subquery.runsInside = Self.keepsRows.contains(subquery.type) ? timesFilled(subquery) : subquery.runs
        }

        /// What one run of a step has in its cost for a step inside it, by the server's account.
        private func charged(_ inner: Node, in node: Node) -> Double {
            if inner.type == "Memoize", let inside = inner.inner.first {
                return (inside.cost * inner.runsInside + max(inner.cost - inside.cost, 0) * inner.runs) / node.runsInside
            }
            return inner.cost * max(inner.runs / node.runsInside, 1)
        }

        /// How often a step runs its subqueries each time it runs itself.
        private func uses(of subqueries: [Node], by node: Node) -> [Use] {
            enum Count {
                case known(Double)
                /// Found from the cost, which has every run in it.
                case fromCost(ClosedRange<Double>)
            }
            let counts: [Count] = subqueries.map { subquery in
                let name = subquery.subplanName, texts = node.texts(naming: subquery), keys = Set(texts.map(\.key))
                if texts.contains(where: { Node.says("hashed \(name)", in: $0.text) }) || keys.contains("One-Time Filter") { return .known(1) }
                if node.type == "Aggregate" {
                    // For each group, but inside `sum(…)` for each row that goes in.
                    let isArgument = texts.contains { $0.key == "Output" && Self.isInCall(name, in: $0.text) }
                    return isArgument ? .fromCost(node.rows...max(node.outer?.rows ?? 1, node.rows)) : .known(node.rows)
                }
                // A hash join runs it for each row of its side, and again for those that may match.
                if keys.contains("Hash Cond") {
                    let side = subquery.parent?.type == "Hash" ? subquery.parent?.inner.first : node.outer
                    return .fromCost((side?.rows ?? node.rows)...(.infinity))
                }
                // A filter runs them for the rows it turns down too.
                if keys.contains(where: { $0.hasSuffix("Filter") || $0 == "Merge Cond" }) { return .fromCost(node.rows...(.infinity)) }
                // An index is asked once in each scan.
                if !keys.isEmpty, keys.isSubset(of: ["Index Cond", "Recheck Cond", "Order By"]) { return .known(1) }
                return .known(node.rows)
            }
            var found = zip(subqueries, counts).map { subquery, count in
                let part = partRead(of: subquery, in: node)
                let runs = if case .known(let runs) = count { runs } else { 0.0 }
                return Use(subquery: subquery, runs: runs, charged: runs * subquery.cost * part, partRead: part)
            }
            let left = node.cost - node.inner.reduce(0) { $0 + charged($1, in: node) } - found.reduce(0) { $0 + $1.charged }
            let each = zip(found, counts).reduce(0) { sum, next in
                if case .known = next.1 { sum } else { sum + next.0.subquery.cost * next.0.partRead }
            }
            let times = each > 0 ? max((left / each).rounded(.down), 0) : 0
            for index in found.indices {
                guard case .fromCost(let range) = counts[index] else { continue }
                found[index].runs = min(max(times, range.lowerBound), range.upperBound)
                found[index].charged = found[index].runs * found[index].subquery.cost * found[index].partRead
            }
            return found
        }

        /// Whether a subquery is in what a function is called with, such as
        /// `sum((SubPlan 1))`. The server writes `COALESCE(` and the like in capitals.
        private static func isInCall(_ name: String, in text: String) -> Bool {
            guard let range = text.range(of: "(\(name)") else { return false }
            return text[..<range.lowerBound].contains(/[\p{Ll}\p{N}_"]\(|FILTER \(WHERE/)
        }

        /// How much of a subquery's rows are read each time, as the planner has
        /// it: one for `EXISTS`, and half of them for `ANY` and `ALL`.
        private func partRead(of subquery: Node, in node: Node) -> Double {
            let name = subquery.subplanName, cost = subquery.cost, start = subquery.number("Startup Cost") ?? 0
            guard !name.isEmpty, cost > 0 else { return 1 }
            let texts = node.texts(naming: subquery).map(\.text)
            if texts.contains(where: { Node.says("EXISTS(\(name)", in: $0) }) { return (start + (cost - start) / subquery.rows) / cost }
            // `(ANY (c.id = (SubPlan 1).col1))`. Before PostgreSQL 17 it does not say.
            let isCompared = texts.contains { $0.contains("(\(name)).col") && $0.contains(/\b(?:ANY|ALL) \(/) }
            return isCompared ? (start + (cost - start) / 2) / cost : 1
        }

        // MARK: Cost

        /// Divides what a step costs between itself and those inside it.
        ///
        /// A limit stops the steps inside it early, and a loop's later runs find
        /// pages already read: they then say more than the step pays, and share
        /// what there is, the ones that it runs again giving way first. The
        /// server also counts what is kept from one run to the next again in
        /// each. That is not work, and is in no step's cost.
        private func divideCost(of node: Node) {
            struct Part {
                let node: Node
                let charged: Double
                /// For all runs of the step.
                let spent: Double
                let isRunAgain: Bool
                /// Of what the other costs in all.
                let share: Double
            }
            var parts = node.inner.map { inner in
                Part(node: inner, charged: charged(inner, in: node), spent: inner.spent, isRunAgain: inner.runs > node.runsInside, share: 1)
            }
            parts += node.uses.map { use in
                // What is kept is made whole, and only the reading of it is less.
                let isKept = use.subquery.runsInside < use.subquery.runs
                let share = use.subquery.runs > 0 ? node.runs * use.runs / use.subquery.runs * (isKept ? 1 : use.partRead) : 0
                return Part(node: use.subquery, charged: use.charged, spent: use.subquery.spent * share, isRunAgain: use.runs > 1, share: share)
            }
            let once = parts.filter { !$0.isRunAgain }.reduce(0) { $0 + $1.charged }
            let onceShare = once > node.cost ? node.cost / once : 1
            let left = max(node.cost - once, 0)
            let again = parts.filter(\.isRunAgain)
            let charged = again.reduce(0) { $0 + $1.charged }
            // Without what they keep: a loop leaves that out of its later runs itself.
            let spent = again.reduce(0) { $0 + $1.spent } / node.runs
            var own = 0.0, againShare = 1.0
            if charged <= left { own = left - charged } else if spent <= left { own = left - spent } else { againShare = left / spent }
            node.ownCost = own * node.runs
            if node.isSubquery, node.runsInside < node.runs {
                node.ownCost *= users[ObjectIdentifier(node)]!.first.map { partRead(of: node, in: $0) } ?? 1
            }
            node.shares = parts.map { ($0.node, $0.share * ($0.isRunAgain ? againShare : onceShare)) }
            node.spent = node.ownCost + zip(parts, node.shares).reduce(0) { $0 + $1.0.node.spent * $1.1.share }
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
