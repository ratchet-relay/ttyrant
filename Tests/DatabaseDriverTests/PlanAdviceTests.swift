import Testing
@testable import DatabaseDriver

@Suite struct PlanAdviceTests {
    private typealias Condition = QueryPlan.Step.Condition

    private func scan(_ cost: Double, _ condition: Condition?, index: String? = nil) -> QueryPlan.Step {
        .init(.scan, name: "Seq Scan", table: "orders", index: index, ownCost: cost, condition: condition)
    }

    private let few = Condition(column: "customer_id", rowsKept: 10)

    @Test func onlyACostlyScanWithAConditionIsACandidate() {
        func places(_ steps: [QueryPlan.Step]) -> [Int] { PlanAdvice.candidates(in: QueryPlan(steps: steps)).map(\.place) }
        let sort = QueryPlan.Step(.sort, name: "Sort", ownCost: 20, steps: [scan(70, few), scan(10, few)])
        #expect(places([sort]) == [1])
        #expect(places([scan(70, nil)]).isEmpty)
        #expect(places([scan(70, few, index: "orders_pkey")]).isEmpty)
        #expect(places([scan(0, few)]).isEmpty)
    }

    @Test func anIndexIsForFewRowsOfALargeTable() {
        func isWorth(_ kept: Double, of rows: Int?, isGuess: Bool = false) -> Bool {
            PlanAdvice.isWorthAnIndex(.init(column: "a", rowsKept: kept, isGuess: isGuess), rows: rows, indexes: [])
        }
        #expect(isWorth(10, of: 1_000_000))
        #expect(!isWorth(10, of: 9_999))
        #expect(!isWorth(10, of: nil))
        #expect(!isWorth(60_000, of: 1_000_000))
        #expect(isWorth(100_000, of: 1_000_000, isGuess: true))
    }

    @Test func anIndexThatStartsWithTheColumnIsEnough() {
        func isWorth(_ parts: [TableDescription.Index.Part], isInUse: Bool = true) -> Bool {
            PlanAdvice.isWorthAnIndex(few, rows: 1_000_000, indexes: [.init(name: "i", parts: parts, method: "btree", isInUse: isInUse)])
        }
        #expect(!isWorth([.init(.column("customer_id")), .init(.column("id"))]))
        #expect(!isWorth([.init(.column("customer_id"))], isInUse: false))
        #expect(isWorth([.init(.column("id")), .init(.column("customer_id"))]))
        #expect(isWorth([.init(.expression("lower(customer_id)"))]))
    }

    @Test func aGuessIsSaidToBeOne() {
        let guess = PlanAdvice.reason(scan(1, few), .init(column: "status", rowsKept: 100_000, isGuess: true), rows: 1_000_000)
        #expect(guess.contains("only guesses") && !guess.contains("100"))
        #expect(!PlanAdvice.reason(scan(1, few), few, rows: 1_000_000).contains("guess"))
    }
}
