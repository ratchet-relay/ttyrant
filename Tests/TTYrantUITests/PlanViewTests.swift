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

    @Test func aCostIsAPartOfTheWholePlans() {
        let lines = PlanLine.lines(of: Self.plan)
        #expect(lines[0].share == 1)
        #expect(lines[0].lines[1].share == 610 / 842.5)
        // No cost from the server: no bar, not an empty one.
        #expect(lines[0].lines[2].lines[0].share == nil)
        #expect(lines[0].lines[0].share == nil)
        let free = PlanLine.lines(of: QueryPlan(steps: [.init(.scan, name: "Result", cost: 0)]))
        #expect(free[0].share == 0)
    }

    /// A limit has only the part of the cost inside it that it expects to use.
    @Test func aStepThatStopsEarlyDoesNotFillEveryBar() {
        let lines = PlanLine.lines(of: QueryPlan(steps: [
            .init(.other, name: "Limit", cost: 0.71, steps: [
                .init(.join, name: "Nested Loop", cost: 9000, steps: [.init(.scan, name: "Seq Scan", cost: 10)])
            ])
        ]))
        #expect(lines[0].share == 0.71 / 9000)
        #expect(lines[0].lines[0].share == 1)
        #expect(lines[0].lines[0].lines[0].share == 10.0 / 9000)
    }

    /// The inner side of a loop has the cost of one run of many.
    @Test func aStepRunManyTimesHasABarForAllOfThem() {
        let inner = QueryPlan.Step(.indexLookup, name: "Index Scan", cost: 8.44, timesRun: 1200)
        let lines = PlanLine.lines(of: QueryPlan(steps: [
            .init(.join, name: "Nested Loop", cost: 10500, steps: [.init(.scan, name: "Seq Scan", cost: 22), inner])
        ]))
        #expect(lines[0].lines[1].share == 8.44 * 1200 / 10500)
        #expect(lines[0].lines[0].share == 22.0 / 10500)
        #expect(PlanText.costHelp(inner).hasPrefix("8.44 each time it runs, about 1,200 times."))
        #expect(PlanText.costHelp(.init(.scan, name: "Seq Scan", cost: 22)) == "22. The bar is against the largest cost in this plan.")
        #expect(PlanText.costHelp(.init(.other, name: "Result")) == "")
    }

    /// Those inside a limit cost more, for all their runs, than the plan does.
    @Test func barsInsideALoopThatStopsEarlyStayInProportion() {
        let lines = PlanLine.lines(of: QueryPlan(steps: [
            .init(.join, name: "Nested Loop", cost: 11000, steps: [
                .init(.other, name: "Limit", cost: 28, timesRun: 400, steps: [
                    .init(.sort, name: "Sort", cost: 5500, timesRun: 400, steps: [
                        .init(.scan, name: "Seq Scan", cost: 1100, timesRun: 400)
                    ])
                ])
            ])
        ]))
        let sort = lines[0].lines[0].lines[0]
        #expect(sort.share == 1)
        #expect(sort.lines[0].share == 0.2)
        #expect(lines[0].share == 0.005)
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
