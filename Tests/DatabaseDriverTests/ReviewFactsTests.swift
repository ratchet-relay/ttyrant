import DatabaseDriver
import Foundation
import Testing

/// What a review is told of a database holds nothing from a row, wherever a
/// driver put it.
@Suite struct ReviewFactsTests {
    private let secret = "ann@example.com"

    private func json(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    @Test func aPlanIsCutDownToItsCoreAtEveryDepth() throws {
        let lookup = QueryPlan.Step(
            .indexLookup, name: "Index Scan on \(secret)", table: "orders", schema: "public", index: "orders_email",
            cost: 8.5, rowCount: 2, details: [.init("Index Cond", "(email = '\(secret)')")])
        let plan = QueryPlan(
            steps: [
                .init(.join, name: "Nested Loop", cost: 20, details: [.init("Filter", secret)], steps: [lookup])
            ], dependsOnValues: true)
        #expect(try json(plan).contains(secret))

        let review = ReviewPlan(connection: "Shop", plan: plan)
        #expect(!(try json(review).contains(secret)))
        #expect(review.connection == "Shop" && review.dependsOnValues)
        #expect(review.steps.map(\.role) == [.join])
        let inner = try #require(review.steps.first?.steps.first)
        #expect(inner.role == .indexLookup && inner.table == "orders" && inner.schema == "public")
        #expect(inner.index == "orders_email" && inner.cost == 8.5 && inner.rowCount == 2)
    }

    @Test func anErrorsWordsArePassedOnOnlyWhenTheDriverVouchesForThem() throws {
        var error = DatabaseError(
            kind: .query, message: "invalid input syntax for type integer: \"\(secret)\"", detail: secret, hint: secret,
            code: "22P02", resultsBefore: [QueryResult(rows: [[secret]])])
        let hidden = ReviewError(connection: "Shop", error)
        #expect(!(try json(hidden).contains(secret)))
        // A function chooses its code, so that can be made from a row as well.
        #expect(hidden.code == nil && hidden.connection == "Shop")

        error.position = 8
        error.setMessageForReview("There is no such column", in: "select emial\nfrom orders")
        let told = ReviewError(connection: "Shop", error)
        #expect(told.message == "There is no such column, at “emial”." && told.code == "22P02")
        error.setMessageForReview("There is no such table", in: "select 1 from orders", name: "orders")
        #expect(error.messageForReview == "There is no such table: “orders”.")
        // What the statement does not say is not repeated.
        error.setMessageForReview("There is no such table", in: "select 1 from reorders", name: secret)
        #expect(error.messageForReview?.contains(secret) == false)
        error.position = 99
        error.setMessageForReview("It has a syntax error", in: "select")
        #expect(error.messageForReview == "It has a syntax error.")

        error.message = "syntax error at or near \"form\""
        error.isMessageFreeOfValues = true
        let shown = ReviewError(connection: "Shop", error)
        #expect(shown.message == error.message)
        #expect(!(try json(shown).contains(secret)))

        struct Other: Error { var text: String }
        #expect(!(try json(ReviewError(connection: "Shop", Other(text: secret))).contains(secret)))
    }

    @Test func aTableHasItsStructureAndNotItsTriggersCode() throws {
        let description = TableDescription(
            columns: [
                .init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: true)),
                .init(name: "email", type: "text", defaultValue: "''"),
                .init(name: "domain", type: "text", generation: .expression("split_part(email, '@', 2)", isStored: true)),
            ],
            primaryKey: .init(name: "users_pkey", columns: ["id"]),
            indexes: [
                .init(
                    name: "users_email", parts: [.init(.expression("lower(email)")), .init(.column("id"), isDescending: true)],
                    method: "btree", predicate: "email <> ''"),
                .init(name: "users_start", parts: [.init(.column("email"), prefixLength: 10)], method: "btree"),
            ],
            triggers: [.init(name: "audit", definition: "create trigger \(secret)", functionDefinition: secret)])
        let table = ReviewTable(
            connection: "Shop", table: .init(kind: .table, schema: "public", name: "users"), description: description,
            statistics: .init(rowCount: nil, bytes: 8192))
        #expect(!(try json(table).contains(secret)))
        #expect(table.triggers == ["audit"])
        #expect(table.rowCount == nil && table.bytes == 8192)
        #expect(table.columns.map(\.isNumbered) == [true, false, false])
        #expect(table.columns[2].expression == "split_part(email, '@', 2)")
        #expect(table.indexes.map(\.parts) == [["(lower(email))", "id DESC"], ["email(10)"]])
    }

    /// As a plugin will send it, one newer than the app too.
    @Test func aPlanGoesThroughJSONAndAnUnknownRoleIsOther() throws {
        let plan = QueryPlan(steps: [
            .init(.scan, name: "Seq Scan", table: "t", details: [.init("Filter", "a")], steps: [.init(.sort, name: "Sort")])
        ])
        let data = try JSONEncoder().encode(plan)
        #expect(try JSONDecoder().decode(QueryPlan.self, from: data) == plan)
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"scan\"", with: "\"teleport\"")
        let read = try JSONDecoder().decode(QueryPlan.self, from: Data(newer.utf8))
        #expect(read.steps[0].role == .other && read.steps[0].name == "Seq Scan")
    }
}
