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
        func keepsFew(_ kept: Double, isRange: Bool = false, isGuess: Bool = false) -> Bool {
            PlanAdvice.keepsFew(.init(column: "a", rowsKept: kept, isRange: isRange), rows: 1_000_000, isGuess: isGuess)
        }
        #expect(keepsFew(10) && keepsFew(10, isRange: true))
        #expect(!keepsFew(60_000))
        // A guess is of no use for a range, however few rows it says.
        #expect(keepsFew(100_000, isGuess: true) && !keepsFew(10, isRange: true, isGuess: true))
        #expect(PlanAdvice.lacksIndex(few, rows: 10_000, indexes: []) && !PlanAdvice.lacksIndex(few, rows: 9_999, indexes: []))
    }

    @Test func anIndexThatStartsWithTheColumnIsEnough() {
        func isWorth(_ parts: [TableDescription.Index.Part], isInUse: Bool = true) -> Bool {
            PlanAdvice.lacksIndex(few, rows: 1_000_000, indexes: [.init(name: "i", parts: parts, method: "btree", isInUse: isInUse)])
        }
        #expect(!isWorth([.init(.column("customer_id")), .init(.column("id"))]))
        #expect(!isWorth([.init(.column("customer_id"))], isInUse: false))
        #expect(isWorth([.init(.column("id")), .init(.column("customer_id"))]))
        #expect(isWorth([.init(.expression("lower(customer_id)"))]))
    }

    @Test func aGuessIsSaidToBeOne() {
        let guess = PlanAdvice.reason(scan(1, few), .init(column: "status", rowsKept: 100_000), rows: 1_000_000, isGuess: true)
        #expect(guess.contains("only guesses") && !guess.contains("100"))
        #expect(!PlanAdvice.reason(scan(1, few), few, rows: 1_000_000, isGuess: false).contains("guess"))
    }
}
