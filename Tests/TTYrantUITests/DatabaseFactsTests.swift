import DatabaseDriver
import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) throws -> String? { nil }
    func setSecret(_ value: String?, for account: String) throws {}
}

/// What was asked of the fake connections, in order.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    var all: [String] { lock.withLock { calls } }
    func add(_ call: String) { lock.withLock { calls.append(call) } }
}

private let secret = "ann@example.com"

private final class LookingConnection: DatabaseConnection {
    let summary = "fake"
    let calls: Calls
    let isRestrictable: Bool

    init(calls: Calls, isRestrictable: Bool) {
        self.calls = calls
        self.isRestrictable = isRestrictable
    }

    func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] { [] }
    func cancel() {}
    func close() async { calls.add("close") }
    func catalog() async throws -> [CatalogNode] { [] }
    func ddl(for object: CatalogObject) async throws -> String { "" }
    func setSchema(_ name: String) async throws { calls.add("schema \(name)") }
    func restrict(to limits: ReadLimits) async throws {
        calls.add("restrict")
        if !isRestrictable { throw DatabaseError(kind: .query, message: "refused for \(secret)") }
    }
    func describe(_ table: CatalogObject) async throws -> TableDescription {
        calls.add("describe")
        return TableDescription(columns: [.init(name: "id", type: "int")], triggers: [.init(name: "t", definition: secret)])
    }
    func statistics(of table: CatalogObject) async throws -> TableStatistics {
        calls.add("statistics")
        return TableStatistics(rowCount: 3, bytes: 8192)
    }
    func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan {
        calls.add("plan")
        if sql == "bad" { throw DatabaseError(kind: .query, message: "not a number: \(secret)", code: "22P02") }
        return QueryPlan(
            steps: [.init(.scan, name: "Seq Scan", table: "users", details: [.init("Filter", secret)])],
            dependsOnValues: !values.isEmpty)
    }
}

private struct LookingDriver: DatabaseDriver {
    let calls: Calls
    var isRestrictable = true
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: [])
    var connectionFields: [ConnectionField] { [ConnectionField(id: "host", label: "Host")] }
    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        LookingConnection(calls: calls, isRestrictable: isRestrictable)
    }
}

@MainActor
@Suite struct DatabaseFactsTests {
    private let calls = Calls()
    private let users = CatalogObject(kind: .table, schema: "public", name: "users")

    private func store(isRestrictable: Bool = true) -> ConnectionStore {
        let driver = LookingDriver(calls: calls, isRestrictable: isRestrictable)
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "a", name: "Shop", driver: "fake", values: ["host": "h"]))
        return store
    }

    @Test func aPlanIsMadeOnARestrictedConnectionOfItsOwn() async throws {
        let plan = try await store().plan("a", database: nil, schema: "sales", "select 1", values: [.number("1")])
        #expect(calls.all == ["restrict", "schema sales", "plan", "close"])
        // The app's own interface gets all of it.
        #expect(plan.steps[0].details == [.init("Filter", secret)])
        #expect(plan.dependsOnValues)
    }

    @Test func statisticsAreReadTheSameWay() async throws {
        let statistics = try await store().statistics("a", database: nil, of: users)
        #expect(statistics == TableStatistics(rowCount: 3, bytes: 8192))
        #expect(calls.all == ["restrict", "statistics", "close"])
    }

    @Test func nothingIsAskedOfAConnectionThatCannotBeRestricted() async throws {
        let store = store(isRestrictable: false)
        await #expect(throws: DatabaseError.self) { try await store.plan("a", database: nil, schema: nil, "select 1") }
        #expect(calls.all == ["restrict", "close"])
        let error = await #expect(throws: ReviewError.self) { try await store.reviewTable("a", database: nil, users) }
        #expect(error?.message.contains(secret) == false)
    }

    @Test func aReviewGetsTheConnectionsNameAndNoValues() async throws {
        let store = store()
        let table = try await store.reviewTable("a", database: nil, users)
        #expect(table.connection == "Shop" && table.rowCount == 3 && table.triggers == ["t"])
        let plan = try await store.reviewPlan("a", database: nil, schema: nil, "select 1")
        #expect(plan.connection == "Shop" && plan.steps.map(\.table) == ["users"])
        let encoded = try JSONEncoder().encode(table) + JSONEncoder().encode(plan)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(secret))
    }

    @Test func aReviewsErrorHasNeitherTheServersWordsNorItsCode() async throws {
        let store = store()
        let error = await #expect(throws: ReviewError.self) {
            try await store.reviewPlan("a", database: nil, schema: nil, "bad")
        }
        #expect(error?.code == nil && error?.connection == "Shop")
        #expect(error?.message.contains(secret) == false)
        #expect(calls.all.last == "close")
    }
}
