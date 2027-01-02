import Testing
@testable import DatabaseDriver

@Suite struct PlanAdviceTests {
    private typealias Condition = QueryPlan.Step.Condition

    private func scan(_ cost: Double, _ condition: Condition?, index: String? = nil) -> QueryPlan.Step {
        .init(.scan, name: "Seq Scan", table: "orders", index: index, ownCost: cost, conditions: condition.map { [$0] } ?? [])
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

    @Test func onlyACostlySortForFewOfItsRowsIsOne() {
        func places(share: Double = 0.001, sort: Double = 30, scan cost: Double = 60, other: Double = 10, index: String? = nil) -> [Int] {
            let gather = QueryPlan.Step(.other, name: "Gather", steps: [scan(cost, nil, index: index)])
            let sorted = QueryPlan.Step(.sort, name: "Sort", ownCost: sort, firstRows: .init(column: "created_at", share: share), steps: [gather])
            return PlanAdvice.sorts(in: QueryPlan(steps: [.init(.other, name: "Limit", ownCost: other, steps: [sorted])])).map(\.place)
        }
        #expect(places() == [1] && places(share: 0.01) == [1])
        #expect(places(share: 0.011).isEmpty)
        #expect(places(index: "orders_pkey").isEmpty)
        // Neither of the two is enough by itself.
        #expect(places(sort: 10, scan: 10, other: 80) == [1] && places(sort: 5, scan: 5, other: 90).isEmpty)
    }

    @Test func anIndexIsForFewRowsOfALargeTable() {
        func keepsFew(_ kept: Double, isRange: Bool = false, isGuess: Bool = false) -> Bool {
            PlanAdvice.keepsFew(.init(column: "a", rowsKept: kept, isRange: isRange), rows: 1_000_000, isGuess: isGuess)
        }
        #expect(keepsFew(10) && keepsFew(10, isRange: true))
        #expect(!keepsFew(60_000))
        // A guess is of no use for a range, however few rows it says.
        #expect(keepsFew(100_000, isGuess: true) && !keepsFew(10, isRange: true, isGuess: true))
        #expect(PlanAdvice.lacksIndex(on: "a", rows: 10_000, indexes: []) && !PlanAdvice.lacksIndex(on: "a", rows: 9_999, indexes: []))
    }

    @Test func anIndexThatStartsWithTheColumnIsEnough() {
        func isWorth(_ parts: [TableDescription.Index.Part], isInUse: Bool = true) -> Bool {
            PlanAdvice.lacksIndex(on: "customer_id", rows: 1_000_000, indexes: [.init(name: "i", parts: parts, method: "btree", isInUse: isInUse)])
        }
        #expect(!isWorth([.init(.column("customer_id")), .init(.column("id"))]))
        #expect(!isWorth([.init(.column("customer_id"))], isInUse: false))
        #expect(isWorth([.init(.column("id")), .init(.column("customer_id"))]))
        #expect(isWorth([.init(.expression("lower(customer_id)"))]))
    }

    private func counting(_ test: QueryPlan.Step.CountTest?, runs: Double?, cost: Double = 50) -> QueryPlan.Step {
        .init(.aggregate, name: "Aggregate", timesRun: runs, ownCost: 1, testedCount: test.flatMap { test in runs.map { .init(test, runs: $0) } }, steps: [scan(cost, nil)])
    }

    @Test func aCountThatRunsOftenAndCostsMuchGetsAdvice() {
        func advice(_ subquery: QueryPlan.Step) -> [Int: PlanAdvice] {
            PlanAdvice.onCounts(in: QueryPlan(steps: [.init(.scan, name: "Seq Scan", table: "customers", ownCost: 50, steps: [subquery])]))
        }
        let found = advice(counting(.isAny, runs: 98_765))
        #expect(found.keys.map { $0 } == [1] && found[1]?.sql == nil)
        #expect(found[1]?.reason.contains("rows of orders about 99,000 times") == true)
        #expect(found[1]?.reason.contains("Use exists (") == true)
        #expect(advice(counting(.isNone, runs: 100))[1]?.reason.contains("Use not exists (") == true)
        for other in [counting(nil, runs: 1000), counting(.isAny, runs: nil), counting(.isAny, runs: 99), counting(.isAny, runs: 1000, cost: 5)] {
            #expect(advice(other).isEmpty)
        }
    }

    @Test func aCountBesideOtherConditionsGoesByTheRowsThatPass() {
        func advice(_ least: Double, cost: Double = 50) -> PlanAdvice? {
            var subquery = counting(.isAny, runs: 2000, cost: cost)
            subquery.testedCount?.leastRuns = least
            return PlanAdvice.onCounts(in: QueryPlan(steps: [.init(.scan, name: "Seq Scan", table: "customers", ownCost: 50, steps: [subquery])]))[1]
        }
        #expect(advice(800)?.reason.contains("rows of orders up to 2,000 times,") == true)
        #expect(advice(99, cost: 5000) == nil && advice(200) == nil && advice(200, cost: 5000) != nil)
    }

    @Test func aComparisonIsToldFromOneOfSeveral() {
        func isAlone(_ text: String) -> Bool? {
            QueryPlan.Step.CountTest.isAlone(from: text.firstRange(of: "(#")!.lowerBound, in: text, escapesWithBackslash: false)
        }
        #expect(isAlone("(# > 0)") == true && isAlone("((# > 0))") == true)
        #expect(isAlone("((c.a = 'x) or (') AND (# > 0))") == false && isAlone("((# > 0) and c.flag and (c.b = 1))") == false)
        for other in ["((c.a = 1) OR (# > 0))", "(NOT (# > 0))", "CASE WHEN (# > 0) THEN 1 END", "((c.a = 1) AND ((c.b = 2) OR (# > 0)))", "<if>(x, (# > 0))"] {
            #expect(isAlone(other) == nil, "\(other)")
        }
    }

    @Test func aLargeTableWithoutStatisticsGetsAdviceWhereItsEstimateMatters() {
        func read(_ name: String, _ role: QueryPlan.Step.Role = .scan, rows: Double = 50, isSelective: Bool = true) -> QueryPlan.Step {
            .init(role, name: "Scan", table: name, rowCount: rows, isSelective: isSelective)
        }
        func places(_ steps: [QueryPlan.Step], rows: Int = 50_000, insteadOfOther: Bool = false) -> [Int] {
            let missing = Dictionary(uniqueKeysWithValues: ["a", "b", "b_1", "b_2"].map { name in
                (CatalogObject(kind: .table, name: name), PlanAdvice.MissingStatistics(rows: rows, sql: "ANALYZE \(name.prefix(1));"))
            })
            return PlanAdvice.onStatistics(in: QueryPlan(steps: steps), missing: missing, insteadOfOther: insteadOfOther).keys.sorted()
        }
        #expect(places([read("a")]) == [0])
        #expect(places([read("a")], rows: 9_999).isEmpty)
        // Other advice is not left out without a word, however few rows there are.
        #expect(places([read("a", isSelective: false), read("known")], rows: 0, insteadOfOther: true) == [0])
        #expect(places([read("known")]).isEmpty && places([read("a", .other)]).isEmpty)
        // All rows of one table are read the same way, whatever their number is.
        #expect(places([read("a", isSelective: false)]).isEmpty)
        #expect(places([.init(.join, name: "Hash Join", steps: [read("known"), read("a", isSelective: false)])]) == [2])
        // One row may be a guess too, but not by all columns of a unique index.
        #expect(places([read("a", .indexLookup, rows: 1)]) == [0])
        let missing = PlanAdvice.MissingStatistics(rows: 50_000, sql: "", uniqueIndexes: ["key": ["x", "y"]])
        let unique = QueryPlan.Step.Lookup.index("key", columns: ["y", "x"]), other = QueryPlan.Step.Lookup.index("other", columns: ["x", "y"])
        #expect(missing.isUnique(unique) && !missing.isUnique(.index("key", columns: ["x"])) && !missing.isUnique(other))
        #expect(missing.isUnique(.any([unique, unique])) && !missing.isUnique(.any([unique, other])))
        #expect(missing.isUnique(.all([unique, other])) && !missing.isUnique(.all([other, other])))
        var step = read("a", .indexLookup, rows: 1)
        func isAdvised() -> Bool {
            !PlanAdvice.onStatistics(in: QueryPlan(steps: [read("known"), step]), missing: [.init(kind: .table, name: "a"): missing], insteadOfOther: true).isEmpty
        }
        #expect(isAdvised())
        step.lookup = unique
        #expect(!isAdvised())
        // Once for a table, and for all partitions of one.
        #expect(places([.init(.other, name: "Append", steps: [read("b_1"), read("b_2"), read("a"), read("a")])]) == [1, 3])
        // Those are large together.
        let parts = QueryPlan(steps: [.init(.other, name: "Append", steps: [read("b_1"), read("b_2"), read("b_2")])])
        func isAdvised(_ rows: Int) -> Bool {
            let missing = PlanAdvice.MissingStatistics(rows: rows, sql: "ANALYZE b;")
            return !PlanAdvice.onStatistics(in: parts, missing: [.init(kind: .table, name: "b_1"): missing, .init(kind: .table, name: "b_2"): missing], insteadOfOther: false).isEmpty
        }
        #expect(isAdvised(5_000) && !isAdvised(4_999))
    }

    @Test func manyTablesAreNotNamed() {
        func reason(_ tables: [String]) -> String { PlanAdvice.reason(.init(.isAny, runs: 1000), isPerProcess: true, tables: tables) }
        #expect(reason(["a", "b", "a"]).contains("counts rows of a and b about 1,000 times in each process,"))
        #expect(reason(["a", "b", "c"]).contains("counts rows about"))
        #expect(reason([]).contains("counts rows about"))
    }

    @Test func anIndexOnTheColumnMustBeOneThatFindsRows() {
        func isUnused(_ indexes: [TableDescription.Index], rows: Int = 1_000_000, isRange: Bool = false) -> Bool {
            PlanAdvice.hasUnusedIndex(.init(column: "email", rowsKept: 10, isRange: isRange, wrapper: .lower), rows: rows, indexes: indexes)
        }
        let plain = TableDescription.Index(name: "i", parts: [.init(.column("email")), .init(.column("id"))], method: "btree")
        #expect(isUnused([plain]) && !isUnused([plain], rows: 9_999) && !isUnused([plain], isRange: true) && !isUnused([]))
        #expect(!isUnused([plain, .init(name: "e", parts: [.init(.expression("lower(email)"))], method: "btree")]))
        for other in [
            TableDescription.Index(name: "i", parts: [.init(.column("id")), .init(.column("email"))], method: "btree"),
            .init(name: "i", parts: plain.parts, method: "gin"), .init(name: "i", parts: plain.parts, method: "btree", predicate: "id > 5"),
            .init(name: "i", parts: plain.parts, method: "btree", isInUse: false),
            .init(name: "i", parts: [.init(.column("email"), prefixLength: 5)], method: "btree"),
        ] { #expect(!isUnused([other])) }
    }

    @Test func valuesAreOnlyDifferentWhereThatIsClear() {
        for (one, other) in [("''", "'x'"), ("0", "5"), ("''::text", "'x'::text"), ("'a b'", "'ab'"), ("'0'::bigint", "5"), ("'-1'::integer", "5"), ("'nan'", "'x'")] { #expect(Condition.areDifferent(one, other)) }
        for (one, other) in [("'X'", "'x'"), ("'x '", "'x'"), ("5", "5"), ("0", "'x'"), ("'5.0'", "'5'"), ("'nan'", "'NaN'"), ("'NaN'::numeric", "'NaN'::numeric"), ("'5'::bigint", "5"), ("'5'::text", "5"), ("'1970-01-01'::date", "'1970-01-01 00:00:00'::timestamp without time zone"), ("'é'", "'e'"), ("'it''s'", "'x'"), ("''", "$1")] {
            #expect(!Condition.areDifferent(one, other), "\(one) \(other)")
        }
    }

    @Test func aGuessIsSaidToBeOne() {
        let guess = PlanAdvice.reason(scan(1, few), .init(column: "status", rowsKept: 100_000), rows: 1_000_000, index: .init(sql: "", isGuess: true))
        #expect(guess.contains("only guesses") && !guess.contains("100"))
        #expect(!PlanAdvice.reason(scan(1, few), few, rows: 1_000_000, index: .init(sql: "")).contains("guess"))
    }

    @Test func ofSeveralColumnsTheOneWithTheFewestRowsForAnyValueIsBest() {
        func best(_ most: [Double?], usual: [Double?] = [], range: Int? = nil, kept: Double = 0) -> String? {
            PlanAdvice.best(of: most.enumerated().map {
                (Condition(column: "c\($0)", rowsKept: 1, isRange: $0 == range),
                 .init(sql: "", mostInOneValue: $1, usualInOneValue: usual.isEmpty ? nil : usual[$0]))
            }, kept: kept)?.condition.column
        }
        #expect(best([0.04, 0.001, 0.002]) == "c1")
        #expect(best([0.3, 0.05]) == "c1")
        #expect(best([0.3, 0.051]) == nil && best([]) == nil)
        // The one that nothing is known of may be the best.
        #expect(best([0.001, nil]) == nil)
        // One with a single common value may be far better for the others, unless the plan keeps too much for that.
        #expect(best([0.1, 0.04], usual: [0.000005, 0.04], kept: 0.000005) == nil)
        #expect(best([0.1, 0.04], usual: [0.000005, 0.04], kept: 0.004) == "c1")
        #expect(best([0.9, 0.001], usual: [0.03, 0.001]) == "c1")
        // So may a range. What a third column keeps is not taken for the range's.
        #expect(best([0.04, 0.1], range: 1, kept: 0.0001) == nil && best([0.04, 0.1], range: 1, kept: 0.02) == "c0")
        #expect(best([0.04, 0.1, 0.25], range: 1, kept: 0.0012) == "c0" && best([0.04, 0.001], range: 1, kept: 0.02) == "c0")
        #expect(best([0.3, 0.001], range: 1, kept: 0.02) == nil)
        var several = scan(1, few)
        several.conditions.append(.init(column: "status", rowsKept: 10))
        let reason = PlanAdvice.reason(several, few, rows: 1_000_000, index: .init(sql: "", mostInOneValue: 0.0002))
        #expect(reason.contains("no value of customer_id is in more than about 200. An index on customer_id may help"))
    }
}
