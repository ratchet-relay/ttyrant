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

        public init(sql: String, isGuess: Bool = false, note: String? = nil) {
            self.sql = sql
            self.note = note
            self.isGuess = isGuess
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

    /// Below this, reading all of a table takes no time worth an index.
    static let leastRows = 10_000
    /// The part of the plan's own cost that a step has to have.
    static let leastShare = 0.15
    /// With more of the table's rows than this, a server may well read all of it even with an index.
    public static let mostKept = 0.05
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

    /// The steps that an index might help, by what the plan alone says. By
    /// their places among the plan's steps, each before those inside it.
    static func candidates(in plan: QueryPlan) -> [(place: Int, step: QueryPlan.Step, condition: QueryPlan.Step.Condition)] {
        let steps = all(plan.steps), whole = cost(steps)
        guard whole > 0 else { return [] }
        return steps.enumerated().compactMap { place, step in
            guard step.role == .scan, step.index == nil, step.table != nil, let condition = step.condition,
                (step.ownCost ?? 0) / whole >= leastShare
            else { return nil }
            return (place, step, condition)
        }
    }

    /// Whether few of a table's rows are kept. Where that is a guess, one
    /// value may well be of few rows, and a range says nothing.
    static func keepsFew(_ condition: QueryPlan.Step.Condition, rows: Int, isGuess: Bool) -> Bool {
        isGuess ? !condition.isRange : condition.rowsKept / Double(rows) <= mostKept
    }

    /// Whether the table is large and no index starts with the column.
    static func lacksIndex(_ condition: QueryPlan.Step.Condition, rows: Int, indexes: [TableDescription.Index]) -> Bool {
        guard rows >= leastRows else { return false }
        // Also one that is hidden, unfinished or for some rows only: that one is for the user to look at, not for a second.
        return !indexes.contains { index in
            switch index.parts.first?.term {
            case .column(let name): name.lowercased() == condition.column.lowercased()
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
        let all = rows.formatted(.number.precision(.significantDigits(1...2)))
        return "This step reads all of \(step.table ?? ""), about \(all) rows. "
            + "The condition is on \(unused.subject), which the index on \(condition.column) does not serve. \(unused.remedy)"
            + (unused.isGuess ? " The server does not know how many rows match. If it is a large part of them, this will not help." : "")
    }

    static func reason(_ step: QueryPlan.Step, _ condition: QueryPlan.Step.Condition, rows: Int, isGuess: Bool) -> String {
        let table = step.table ?? ""
        let all = rows.formatted(.number.precision(.significantDigits(1...2)))
        let kept = max(condition.rowsKept.rounded(), 1)
        let reads = "This step reads all of \(table), about \(all) rows, "
        let helps = "An index on \(condition.column) may help, but makes writes to the table slower."
        guard !isGuess else {
            return reads + "to find those with the right \(condition.column). \(helps) "
                + "The server only guesses how many rows match. If it is a large part of them, the index will not help."
        }
        return reads + "to keep about \(kept.formatted(.number.precision(.fractionLength(0)))). \(helps)"
    }
}

extension DatabaseConnection {
    /// Advice on a plan that this connection made, by the places of its steps,
    /// each before those inside it. None where anything is not known: wrong
    /// advice is worse than none. Only on a connection held to looking.
    public func advice(on plan: QueryPlan) async -> [Int: PlanAdvice] {
        var advice = PlanAdvice.onCounts(in: plan)
        // A plan can read one table several times.
        var tables: [CatalogObject: (rows: Int, indexes: [TableDescription.Index])?] = [:]
        for (place, step, condition) in PlanAdvice.candidates(in: plan) where advice[place] == nil {
            guard !Task.isCancelled, let name = step.table else { break }
            let table = CatalogObject(kind: .table, schema: step.schema, name: name)
            if tables[table] == nil { tables[table] = .some(await largeTable(table)) }
            guard let (rows, indexes) = tables[table] ?? nil else { continue }
            if PlanAdvice.hasUnusedIndex(condition, rows: rows, indexes: indexes) {
                if let unused = try? await unusedIndex(for: condition, on: table) {
                    advice[place] = PlanAdvice(reason: PlanAdvice.reason(step, condition, rows: rows, unused: unused), sql: unused.sql)
                }
                continue
            }
            guard condition.wrapper == nil, PlanAdvice.lacksIndex(condition, rows: rows, indexes: indexes),
                let index = try? await indexStatement(for: condition, on: table),
                PlanAdvice.keepsFew(condition, rows: rows, isGuess: index.isGuess)
            else { continue }
            advice[place] = PlanAdvice(
                reason: [PlanAdvice.reason(step, condition, rows: rows, isGuess: index.isGuess), index.note]
                    .compactMap { $0 }.joined(separator: " "),
                sql: index.sql)
        }
        return advice
    }

    /// A table's rows and indexes, or nil for one too small to need an index. That is asked first, as it takes the least.
    private func largeTable(_ table: CatalogObject) async -> (rows: Int, indexes: [TableDescription.Index])? {
        guard let rows = try? await statistics(of: table).rowCount, rows >= PlanAdvice.leastRows,
            let indexes = try? await describe(table).indexes
        else { return nil }
        return (rows, indexes)
    }
}
