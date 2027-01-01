import AppKit
import DatabaseDriver
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct PlanViewTests {
    private static let plan = QueryPlan(steps: [
        .init(
            .join, name: "Hash Join", cost: 842.5, rowCount: 1200,
            details: [.init("Hash Cond", "(o.user_id = u.id)")],
            steps: [
                .init(
                    .scan, name: "Seq Scan", table: "orders", schema: "public", cost: 610, rowCount: 48000,
                    details: [.init("Filter", "(total > 100)\nand more")]),
                .init(
                    .other, name: "Hash", cost: 12, rowCount: 300,
                    steps: [.init(.indexLookup, name: "Index Scan", table: "users", index: "users_pkey", rowCount: 300.4)]),
            ])
    ])

    @Test func aStepHasItsDetailsBeforeTheStepsInsideIt() {
        let lines = PlanLine.lines(of: Self.plan)
        #expect(lines.count == 1)
        #expect(lines[0].lines.map(\.content) == [
            .detail(.init("Hash Cond", "(o.user_id = u.id)")), .step(Self.plan.steps[0].steps[0]),
            .step(Self.plan.steps[0].steps[1]),
        ])
    }

    /// A step inside which the cost is does not look expensive itself.
    @Test func aBarIsForWhatAStepCostsByItself() {
        let lines = PlanLine.lines(of: QueryPlan(steps: [
            .init(.sort, name: "Sort", cost: 100, ownCost: 10, steps: [
                .init(.scan, name: "Seq Scan", cost: 90, ownCost: 90), .init(.other, name: "Result"),
            ])
        ]))
        #expect(lines[0].share == 0.1)
        #expect(lines[0].lines[0].share == 0.9)
        // No cost from the server: no bar, not an empty one.
        #expect(lines[0].lines[1].share == nil)
        let free = PlanLine.lines(of: QueryPlan(steps: [.init(.scan, name: "Result", cost: 0, ownCost: 0)]))
        #expect(free[0].share == 0)
    }

    @Test func aCostsHelpSaysWhatTheServerGave() {
        let inner = QueryPlan.Step(.indexLookup, name: "Index Scan", cost: 8.44, timesRun: 1200)
        #expect(PlanText.costHelp(inner) == "The server's cost for this step is 8.44 each time it runs, about 1,200 times.")
        #expect(PlanText.costHelp(.init(.sort, name: "Sort", cost: 22, steps: [inner])) == "With the steps inside it, the server's cost is 22.")
        #expect(PlanText.costHelp(.init(.other, name: "Result")) == "")
    }

    @Test func aStepSaysItsShareAndItsRows() {
        #expect(PlanText.share(0.714) == "71%" && PlanText.share(0.004) == "<1%" && PlanText.share(0) == "0%" && PlanText.share(nil) == "")
        #expect(PlanText.flow(.init(.scan, name: "", rowCount: 48000)) == "~48,000 rows")
        #expect(PlanText.flow(.init(.scan, name: "", rowCount: 1, timesRun: 1200, totalRows: 1200)) == "~1 row × 1,200 runs")
        #expect(PlanText.flow(.init(.join, name: "", timesRun: 20, totalRows: 400)) == "~20 rows × 20 runs")
        #expect(PlanText.flow(.init(.sort, name: "")) == "")
        #expect(PlanText.flow(.init(.scan, name: "", rowCount: 5000, isPerProcess: true)) == "~5,000 rows per process")
    }

    @Test func rowCountsAreMarkedAsEstimates() {
        #expect(PlanText.rows(48000) == "~48,000")
        #expect(PlanText.rows(300.4) == "~300")
        #expect(PlanText.rows(nil) == "")
        #expect(PlanText.cost(842.5) == "842.5")
        #expect(PlanText.cost(610) == "610")
        #expect(PlanText.cost(nil) == "")
    }

    @Test func aStepSaysItsTableAndIndex() {
        let scan = Self.plan.steps[0].steps[0]
        let lookup = Self.plan.steps[0].steps[1].steps[0]
        #expect(PlanText.place(of: scan) == "orders")
        #expect(PlanText.fullPlace(of: scan) == "public.orders")
        #expect(PlanText.place(of: lookup) == "users · users_pkey")
        #expect(PlanText.place(of: Self.plan.steps[0]) == "")
        #expect(PlanText.detail(scan.details[0]) == "Filter: (total > 100) and more")
    }

    /// A condition can list thousands of values.
    @Test func aLongDetailIsCutForItsLineAndItsTooltip() {
        let long = QueryPlan.Step.Detail("Filter", String(repeating: "1234567,\n", count: 20_000))
        let line = PlanText.detail(long)
        #expect(line.count == "Filter: ".count + 501 && line.hasSuffix("…") && !line.contains(where: \.isNewline))
        #expect(PlanText.detailHelp(long).count == "Filter: ".count + 4001)
        let short = QueryPlan.Step.Detail("Filter", "(total > 100)")
        #expect(PlanText.detail(short) == "Filter: (total > 100)" && PlanText.detailHelp(short) == PlanText.detail(short))
    }

    @Test func theFooterSaysWhatAPlanIsNot() {
        func footer(_ plan: QueryPlan, unseen: String?) -> String { QueryText.line(PlanText.footer(plan, unseen: unseen)) }
        let plain = footer(Self.plan, unseen: nil)
        #expect(plain == "Estimated by the server, not run · Costs compare within this plan only")
        #expect(footer(QueryPlan(steps: [], dependsOnValues: true), unseen: nil).hasSuffix("Other values could get another plan"))
        #expect(footer(Self.plan, unseen: "in a transaction") == "Does not see this tab's transaction · " + plain)
        #expect(footer(Self.plan, unseen: "holds temporary tables") == "Does not see this tab's session · " + plain)
        #expect(PlanText.unseenNote("in a transaction")
            == "This tab is in a transaction. Plans are made on a connection of their own, which does not see that.")
    }

    @Test func thePlanOpensWithEveryStepShowing() throws {
        let outline = PlanOutline()
        outline.show(Self.plan)
        let view = try #require(outline.scrollView.documentView as? NSOutlineView)
        // Four steps and two details.
        #expect(view.numberOfRows == 6)
        outline.show(nil)
        #expect(view.numberOfRows == 0)
    }
}
