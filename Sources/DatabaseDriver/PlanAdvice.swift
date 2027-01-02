/// What could make a plan cheaper, for the step it is about.
public struct PlanAdvice: Equatable, Sendable {
    /// Why, as sentences for the user.
    public var reason: String
    /// The statement that does it, which the app never runs by itself. Nil
    /// where the user's own statement is what to change.
    public var sql: String?

    public init(reason: String, sql: String? = nil) {
        self.reason = reason
        self.sql = sql
    }

    /// An index that a driver would make for a condition.
    public struct Index: Equatable, Sendable {
        public var sql: String
        /// Whether the server knows nothing of the column's values, so that
        /// the rows it says are kept are a fixed part of any table.
        public var isGuess: Bool
        /// What to know before running it, as sentences for the user.
        public var note: String?
        /// The part of the table's rows that the column's most common value
        /// is in. Nil where the driver does not know.
        public var mostInOneValue: Double?
        /// The part that each of its other values is in, on average. Nil where there are none, or none stands out.
        public var usualInOneValue: Double?

        public init(sql: String, isGuess: Bool = false, note: String? = nil, mostInOneValue: Double? = nil, usualInOneValue: Double? = nil) {
            self.sql = sql
            self.note = note
            self.isGuess = isGuess
            self.mostInOneValue = mostInOneValue
            self.usualInOneValue = usualInOneValue
        }
    }

    /// Why an index on a column does not serve a condition, and what would.
    public struct UnusedIndex: Equatable, Sendable {
        /// What the condition is on, such as `lower(email)`.
        public var subject: String
        /// What to do about it, as sentences for the user.
        public var remedy: String
        /// An index that serves the condition. Nil where the statement is what to change.
        public var sql: String?
        /// Whether the server knows nothing of how many rows match.
        public var isGuess: Bool

        public init(subject: String, remedy: String, sql: String? = nil, isGuess: Bool = false) {
            self.subject = subject
            self.remedy = remedy
            self.sql = sql
            self.isGuess = isGuess
        }
    }

    /// What to write in place of a condition on the day of a time.
    public static func dayRemedy(_ column: String) -> String {
        "Compare \(column) itself instead: \(column) >= the day and \(column) < the day after."
    }

    /// What to write in place of a condition on `coalesce`, whose other value is not the one looked for.
    public static func fallbackRemedy(_ column: String) -> String {
        "Compare \(column) itself instead: a null does not match this value either way."
    }

    /// A table that the server has no statistics on.
    public struct MissingStatistics: Equatable, Sendable {
        /// About how many rows it has, by its size alone.
        public var rows: Int
        /// The statement that has the server collect them.
        public var sql: String
        /// The columns of each unique index, by its name.
        public var uniqueIndexes: [String: Set<String>]

        public init(rows: Int, sql: String, uniqueIndexes: [String: Set<String>] = [:]) {
            self.rows = rows
            self.sql = sql
            self.uniqueIndexes = uniqueIndexes
        }

        /// Whether a step finds one row at most for each value, which takes no statistics to tell.
        func isUnique(_ lookup: QueryPlan.Step.Lookup) -> Bool {
            switch lookup {
            case .index(let name, let columns): uniqueIndexes[name]?.isSubset(of: columns) == true
            case .any(let parts): parts.allSatisfy(isUnique)
            case .all(let parts): parts.contains(where: isUnique)
            }
        }
    }

    /// Below this, reading all of a table takes no time worth an index.
    static let leastRows = 10_000
    /// The part of the plan's own cost that a step has to have.
    static let leastShare = 0.15
    /// With more of the table's rows than this, a server may well read all of it even with an index.
    public static let mostKept = 0.05
    /// The same for the first rows in an order. Less, as an index gives them one by one, from anywhere in the table: with a
    /// table larger than its cache, PostgreSQL 18 stops using one between 1 and 1.5 percent.
    static let mostTaken = 0.01
    /// A subquery that runs less often than this is no loop worth rewriting.
    static let leastRuns = 100.0

    private static func all(_ steps: [QueryPlan.Step]) -> [QueryPlan.Step] { steps.flatMap { [$0] + all($0.steps) } }
    private static func cost(_ steps: [QueryPlan.Step]) -> Double { steps.reduce(0) { $0 + ($1.ownCost ?? 0) } }

    /// Advice on the subqueries that count rows only to see whether there are
    /// any, by the places of their first steps. The plan alone says enough.
    static func onCounts(in plan: QueryPlan) -> [Int: PlanAdvice] {
        let steps = all(plan.steps), whole = cost(steps)
        guard whole > 0 else { return [:] }
        return steps.enumerated().reduce(into: [:]) { advice, each in
            let step = each.element, inside = all([step])
            guard let count = step.testedCount, count.leastRuns >= leastRuns else { return }
            // The server's cost is for all the runs there can be.
            let all = cost(inside), least = all * count.leastRuns / count.runs
            guard least > 0, least / (whole - all + least) >= leastShare else { return }
            advice[each.offset] = PlanAdvice(reason: reason(count, isPerProcess: step.isPerProcess, tables: inside.compactMap(\.table)))
        }
    }

    static func reason(_ count: QueryPlan.Step.TestedCount, isPerProcess: Bool, tables: [String]) -> String {
        let names = tables.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        // A table in partitions can have a thousand.
        let counted = (1...2).contains(names.count) ? "rows of \(names.joined(separator: " and "))" : "rows"
        let times = (count.leastRuns < count.runs * 0.99 ? "up to " : "about ") + count.runs.formatted(.number.precision(.significantDigits(1...2))) + " times" + (isPerProcess ? " in each process" : "")
        let pattern = count.test == .isAny ? "exists (select 1 from …)" : "not exists (select 1 from …)"
        let gain = "It gives the same result, can stop at the first match, and may let the server join the tables instead."
        guard !count.isUsedElsewhere else {
            return "The statement uses this count elsewhere, and here counts \(counted) \(times) more, only to see whether there are any. "
                + "Keep the count where it is used, and test with \(pattern) instead of comparing it with a number. \(gain)"
        }
        return "This subquery counts \(counted) \(times), only to see whether there are any. "
            + "Use \(pattern) instead of comparing the count with a number. \(gain)"
    }

    /// The table that a step reads.
    private static func tableRead(by step: QueryPlan.Step) -> CatalogObject? {
        guard [.scan, .indexLookup].contains(step.role), let name = step.table else { return nil }
        return CatalogObject(kind: .table, schema: step.schema, name: name)
    }

    static func tablesRead(in plan: QueryPlan) -> Set<CatalogObject> { Set(all(plan.steps).compactMap(tableRead)) }

    /// What is missing on the table that a step reads, where the step's estimate needs it.
    private static func lacking(_ step: QueryPlan.Step, _ missing: [CatalogObject: MissingStatistics]) -> MissingStatistics? {
        guard let table = tableRead(by: step), let found = missing[table], step.lookup.map(found.isUnique) != true else { return nil }
        return found
    }

    /// Advice to collect statistics, each on the first step whose estimate
    /// needs them. Only where there are many rows in all that one statement is for, such as the partitions of a table, and once for those.
    /// Where it comes instead of other advice, it is for every such step: that advice is never left out without a word.
    static func onStatistics(in plan: QueryPlan, missing: [CatalogObject: MissingStatistics], insteadOfOther: Bool) -> [Int: PlanAdvice] {
        let steps = all(plan.steps), hasJoin = steps.contains { $0.role == .join }
        let rows = tablesRead(in: plan).compactMap { missing[$0] }.reduce(into: [:]) { $0[$1.sql, default: 0] += $1.rows }
        var given: Set<String> = []
        return steps.enumerated().reduce(into: [:]) { advice, each in
            let step = each.element
            guard let found = lacking(step, missing),
                insteadOfOther || (rows[found.sql, default: 0] >= leastRows && (step.isSelective || hasJoin)), given.insert(found.sql).inserted
            else { return }
            advice[each.offset] = PlanAdvice(
                reason: "The server has no statistics on \(step.table ?? ""), so it guesses how many rows there are, and the plan may be a poor one. "
                    + "Collect them, then run Explain again: the plan and the advice on it may change.",
                sql: found.sql)
        }
    }

    /// The steps that an index might help, by what the plan alone says. By
    /// their places among the plan's steps, each before those inside it.
    static func candidates(in plan: QueryPlan) -> [(place: Int, step: QueryPlan.Step)] {
        let steps = all(plan.steps), whole = cost(steps)
        guard whole > 0 else { return [] }
        return steps.enumerated().compactMap { place, step in
            guard step.role == .scan, step.index == nil, step.table != nil, !step.conditions.isEmpty,
                (step.ownCost ?? 0) / whole >= leastShare
            else { return nil }
            return (place, step)
        }
    }

    /// The sorts that an index might save, each with the scan that gives it its rows. By their places, as `candidates`.
    static func sorts(in plan: QueryPlan) -> [(place: Int, scan: QueryPlan.Step, firstRows: QueryPlan.Step.FirstRows)] {
        let steps = all(plan.steps), whole = cost(steps)
        guard whole > 0 else { return [] }
        return steps.enumerated().compactMap { place, step in
            guard step.role == .sort, let firstRows = step.firstRows, firstRows.share <= mostTaken,
                let scan = all(step.steps).first(where: { $0.table != nil }), scan.role == .scan, scan.index == nil,
                ((step.ownCost ?? 0) + (scan.ownCost ?? 0)) / whole >= leastShare
            else { return nil }
            return (place, scan, firstRows)
        }
    }

    /// Whether few of a table's rows are kept. Where that is a guess, one
    /// value may well be of few rows, and a range says nothing.
    static func keepsFew(_ condition: QueryPlan.Step.Condition, rows: Int, isGuess: Bool) -> Bool {
        isGuess ? !condition.isRange : condition.rowsKept / Double(rows) <= mostKept
    }

    /// Of several columns that a step tests, the one whose index leaves the
    /// fewest rows to read, whatever the values are. Nil where a value of each can be in many rows,
    /// and where another column may be better for the values there are:
    /// nothing is known of it, it is tested for a range, or only its most
    /// common value is in many rows. `kept` is the part of the rows that passes all.
    static func best(
        of found: [(condition: QueryPlan.Step.Condition, index: Index)], kept: Double
    ) -> (condition: QueryPlan.Step.Condition, index: Index)? {
        let known = found.compactMap { each in each.index.mostInOneValue.map { (found: each, most: $0) } }
        guard known.count == found.count,
            let best = known.filter({ !$0.found.condition.isRange && $0.most <= mostKept }).min(by: { $0.most < $1.most })
        else { return nil }
        // What the doubtful columns keep together: each keeps that much at least.
        var left = kept / best.most, isInDoubt = false
        for other in known where other.found.condition.column != best.found.condition.column {
            if other.found.condition.isRange || (other.most > mostKept && (other.found.index.usualInOneValue ?? other.most) < best.most) {
                isInDoubt = true
            } else {
                left /= other.most
            }
        }
        return isInDoubt && left < best.most ? nil : best.found
    }

    /// Whether the table is large and no index starts with the column.
    static func lacksIndex(on column: String, rows: Int, indexes: [TableDescription.Index]) -> Bool {
        guard rows >= leastRows else { return false }
        // Also one that is hidden, unfinished or for some rows only: that one is for the user to look at, not for a second.
        return !indexes.contains { index in
            switch index.parts.first?.term {
            case .column(let name): name.lowercased() == column.lowercased()
            case .expression, nil: false
            }
        }
    }

    /// Whether the table is large and has an index that would find rows by
    /// the column alone, and none that starts with an expression: that may be the one advised.
    static func hasUnusedIndex(_ condition: QueryPlan.Step.Condition, rows: Int, indexes: [TableDescription.Index]) -> Bool {
        guard rows >= leastRows, !condition.isRange else { return false }
        var isFound = false
        for index in indexes {
            guard let part = index.parts.first else { continue }
            switch part.term {
            case .expression: return false
            case .column(let name):
                if name.lowercased() == condition.column.lowercased(), index.isInUse, index.predicate == nil, index.method == "btree", part.prefixLength == nil {
                    isFound = true
                }
            }
        }
        return isFound
    }

    static func reason(_ step: QueryPlan.Step, _ condition: QueryPlan.Step.Condition, rows: Int, unused: UnusedIndex) -> String {
        return "This step reads all of \(step.table ?? ""), about \(about(Double(rows))) rows. "
            + "The condition is on \(unused.subject), which the index on \(condition.column) does not serve. \(unused.remedy)"
            + (unused.isGuess ? " The server does not know how many rows match. If it is a large part of them, this will not help." : "")
    }

    private static func about(_ rows: Double) -> String { rows.formatted(.number.precision(.significantDigits(1...2))) }

    static func reason(_ firstRows: QueryPlan.Step.FirstRows, of table: String, rows: Int) -> String {
        "This step sorts all of \(table), about \(about(Double(rows))) rows, and only the first by \(firstRows.column) are used. "
            + "With an index on \(firstRows.column), the server can read those and stop, but writes to the table are slower."
    }

    static func reason(_ step: QueryPlan.Step, _ condition: QueryPlan.Step.Condition, rows: Int, index: Index) -> String {
        let table = step.table ?? ""
        let reads = "This step reads all of \(table), about \(about(Double(rows))) rows, "
        let helps = "An index on \(condition.column) may help, but makes writes to the table slower."
        guard !index.isGuess else {
            return reads + "to find those with the right \(condition.column). \(helps) "
                + "The server only guesses how many rows match. If it is a large part of them, the index will not help."
        }
        guard step.conditions.count == 1 else {
            let most = max(((index.mostInOneValue ?? 1) * Double(rows)).rounded(), 1)
            return reads + "to keep those that pass all of its conditions. By the server's statistics, no value of \(condition.column) "
                + "is in more than about \(about(most)). \(helps)"
        }
        let kept = max(condition.rowsKept.rounded(), 1)
        return reads + "to keep about \(kept.formatted(.number.precision(.fractionLength(0)))). \(helps)"
    }
}

extension DatabaseConnection {
    /// Advice on a plan that this connection made, by the places of its steps,
    /// each before those inside it. None where anything is not known: wrong
    /// advice is worse than none. Only on a connection held to looking.
    public func advice(on plan: QueryPlan) async -> [Int: PlanAdvice] {
        let read = PlanAdvice.tablesRead(in: plan)
        // Without an answer, advice goes by the plan alone.
        let missing = read.isEmpty ? [:] : (try? await missingStatistics(among: read)) ?? [:]
        // How often a count is made, and its part of the cost, depend on every table of the plan, also on a small one.
        let counts = PlanAdvice.onCounts(in: plan)
        let statistics = PlanAdvice.onStatistics(in: plan, missing: missing, insteadOfOther: !counts.isEmpty)
        var advice = statistics.isEmpty ? counts : statistics
        // A plan can read one table several times.
        var tables: [CatalogObject: (rows: Int, indexes: [TableDescription.Index])?] = [:]
        /// The table a step reads, where it is large enough for an index.
        func large(readBy step: QueryPlan.Step) async -> (table: CatalogObject, rows: Int, indexes: [TableDescription.Index])? {
            guard !Task.isCancelled, let name = step.table else { return nil }
            let table = CatalogObject(kind: .table, schema: step.schema, name: name)
            guard missing[table] == nil else { return nil }
            if tables[table] == nil { tables[table] = .some(await largeTable(table)) }
            return (tables[table] ?? nil).map { (table, $0.rows, $0.indexes) }
        }
        for (place, step) in PlanAdvice.candidates(in: plan) where advice[place] == nil {
            guard let (table, rows, indexes) = await large(readBy: step) else { continue }
            // An expression, or a column compared as another type, is only understood where it is all that is tested.
            if step.conditions.count == 1, let only = step.conditions.first {
                if PlanAdvice.hasUnusedIndex(only, rows: rows, indexes: indexes) {
                    if let unused = try? await unusedIndex(for: only, on: table) {
                        advice[place] = PlanAdvice(reason: PlanAdvice.reason(step, only, rows: rows, unused: unused), sql: unused.sql)
                    }
                    continue
                }
                guard only.wrapper == nil else { continue }
            }
            guard let (condition, index) = await missingIndex(for: step.conditions, on: table, rows: rows, indexes: indexes)
            else { continue }
            advice[place] = PlanAdvice(
                reason: [PlanAdvice.reason(step, condition, rows: rows, index: index), index.note]
                    .compactMap { $0 }.joined(separator: " "),
                sql: index.sql)
        }
        for (place, scan, firstRows) in PlanAdvice.sorts(in: plan) where advice[place] == nil {
            guard let (table, rows, indexes) = await large(readBy: scan),
                PlanAdvice.lacksIndex(on: firstRows.column, rows: rows, indexes: indexes),
                let index = try? await indexStatement(forOrderBy: firstRows.column, on: table)
            else { continue }
            advice[place] = PlanAdvice(
                reason: [PlanAdvice.reason(firstRows, of: table.name, rows: rows), index.note].compactMap { $0 }.joined(separator: " "),
                sql: index.sql)
        }
        return advice
    }

    /// The index to advise, and the condition it is for.
    private func missingIndex(
        for conditions: [QueryPlan.Step.Condition], on table: CatalogObject, rows: Int, indexes: [TableDescription.Index]
    ) async -> (QueryPlan.Step.Condition, PlanAdvice.Index)? {
        func isMissing(_ condition: QueryPlan.Step.Condition) -> Bool { PlanAdvice.lacksIndex(on: condition.column, rows: rows, indexes: indexes) }
        if conditions.count == 1, let only = conditions.first {
            guard isMissing(only), let index = try? await indexStatement(for: only, on: table),
                PlanAdvice.keepsFew(only, rows: rows, isGuess: index.isGuess)
            else { return nil }
            return (only, index)
        }
        guard conditions.contains(where: { !$0.isRange && isMissing($0) }) else { return nil }
        var found: [(condition: QueryPlan.Step.Condition, index: PlanAdvice.Index)] = []
        for condition in conditions {
            // Without an answer for one of them, which is best is not known.
            do {
                if let index = try await indexStatement(for: condition, on: table) { found.append((condition, index)) }
            } catch { return nil }
        }
        // Where the best one has an index already, or may have no use for one, a lesser one is not advised in its place.
        guard let best = PlanAdvice.best(of: found, kept: conditions[0].rowsKept / Double(rows)), !best.condition.isInDoubt, isMissing(best.condition) else { return nil }
        return (best.condition, best.index)
    }

    /// A table's rows and indexes, or nil for one too small to need an index. That is asked first, as it takes the least.
    private func largeTable(_ table: CatalogObject) async -> (rows: Int, indexes: [TableDescription.Index])? {
        guard let rows = try? await statistics(of: table).rowCount, rows >= PlanAdvice.leastRows,
            let indexes = try? await describe(table).indexes
        else { return nil }
        return (rows, indexes)
    }
}
