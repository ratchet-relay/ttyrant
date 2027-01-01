/// What could make a plan cheaper, for the step it is about.
public struct PlanAdvice: Equatable, Sendable {
    /// Why, as sentences for the user.
    public var reason: String
    /// The statement that does it, which the app never runs by itself.
    public var sql: String

    public init(reason: String, sql: String) {
        self.reason = reason
        self.sql = sql
    }

    /// Below this, reading all of a table takes no time worth an index.
    static let leastRows = 10_000
    /// The part of the plan's own cost that a step has to have.
    static let leastShare = 0.15
    /// With more of the table's rows than this, a server may well read all of it even with an index.
    static let mostKept = 0.05

    /// The steps that an index might help, by what the plan alone says. By
    /// their places among the plan's steps, each before those inside it.
    static func candidates(in plan: QueryPlan) -> [(place: Int, step: QueryPlan.Step, condition: QueryPlan.Step.Condition)] {
        func all(_ steps: [QueryPlan.Step]) -> [QueryPlan.Step] { steps.flatMap { [$0] + all($0.steps) } }
        let steps = all(plan.steps)
        let whole = steps.reduce(0) { $0 + ($1.ownCost ?? 0) }
        guard whole > 0 else { return [] }
        return steps.enumerated().compactMap { place, step in
            guard step.role == .scan, step.index == nil, step.table != nil, let condition = step.condition,
                (step.ownCost ?? 0) / whole >= leastShare
            else { return nil }
            return (place, step, condition)
        }
    }

    /// Nil unless the table is large, few of its rows are kept and no index starts with the column.
    static func isWorthAnIndex(_ condition: QueryPlan.Step.Condition, rows: Int?, indexes: [TableDescription.Index]) -> Bool {
        guard let rows, rows >= leastRows else { return false }
        // A guess says nothing of how many there are.
        guard condition.isGuess || condition.rowsKept / Double(rows) <= mostKept else { return false }
        // Also one that is hidden, unfinished or for some rows only: that one is for the user to look at, not for a second.
        return !indexes.contains { index in
            switch index.parts.first?.term {
            case .column(let name): name.lowercased() == condition.column.lowercased()
            case .expression, nil: false
            }
        }
    }

    static func reason(_ step: QueryPlan.Step, _ condition: QueryPlan.Step.Condition, rows: Int) -> String {
        let table = step.table ?? ""
        let all = rows.formatted(.number.precision(.significantDigits(1...2)))
        let kept = max(condition.rowsKept.rounded(), 1)
        let reads = "This step reads all of \(table), about \(all) rows, "
        let helps = "An index on \(condition.column) may help, but makes writes to the table slower."
        guard !condition.isGuess else {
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
        var advice: [Int: PlanAdvice] = [:]
        for (place, step, condition) in PlanAdvice.candidates(in: plan) {
            guard !Task.isCancelled, let name = step.table else { break }
            let table = CatalogObject(kind: .table, schema: step.schema, name: name)
            guard let rows = try? await statistics(of: table).rowCount,
                let indexes = try? await describe(table).indexes,
                PlanAdvice.isWorthAnIndex(condition, rows: rows, indexes: indexes),
                let sql = try? await indexStatement(for: condition, on: table)
            else { continue }
            advice[place] = PlanAdvice(reason: PlanAdvice.reason(step, condition, rows: rows), sql: sql)
        }
        return advice
    }
}
