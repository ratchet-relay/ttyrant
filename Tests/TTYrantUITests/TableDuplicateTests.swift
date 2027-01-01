import DatabaseDriver
import Foundation
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

private struct State {
    var ran: [String] = []
    /// What each statement fails with, and whether one waits to be stopped.
    var failures: [String: DatabaseError] = [:]
    var waitsOn: String?
    var isStopped = false
    /// What the connection says of a new table.
    var warning: String?
    var open = 0
}

/// A server without transactions around its DDL, as MySQL is.
private struct ServerDriver: DatabaseDriver {
    let id = "server"
    let name = "Server"
    let dialect = SQLDialect(keywords: [])
    let connectionFields: [ConnectionField] = []
    let state = OSAllocatedUnfairLock(initialState: State())

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        state.withLock { $0.open += 1 }
        return Connection(state: state)
    }

    struct Connection: DatabaseConnection {
        let state: OSAllocatedUnfairLock<State>
        let summary = "Server"

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            state.withLock { $0.ran.append(sql) }
            while state.withLock({ $0.waitsOn == sql }) {
                if state.withLock({ $0.isStopped }) { throw DatabaseError(kind: .canceled, message: "stopped") }
                try? await Task.sleep(for: .milliseconds(5))
            }
            if let failure = state.withLock({ $0.failures[sql] }) { throw failure }
            return []
        }
        func cancel() { state.withLock { $0.isStopped = true } }
        func catalog() async throws -> [CatalogNode] {
            let isMade = state.withLock { $0.ran.contains("finish") && $0.failures.isEmpty }
            let names = ["orders"] + (isMade ? ["orders_copy"] : [])
            return [CatalogNode(name: "shop", kind: "schema", children: names.map { CatalogNode(name: $0, kind: "table") })]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
            TableDuplicateScript(setup: "setup", create: "create", finish: "finish", undo: "undo")
        }
        func warning(creating table: CatalogObject) async throws -> String? { state.withLock { $0.warning.map { "\(table.name): \($0)" } } }
        func close() async { state.withLock { $0.open -= 1 } }
    }
}

@MainActor
@Suite struct TableDuplicateTests {
    private let driver = ServerDriver()
    private let orders = CatalogObject(kind: .table, schema: "shop", name: "orders")

    private func waitFor(_ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    private func store() async -> ConnectionStore {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: [:]))
        store.connect("s")
        await waitFor { if case .connected = store.state("s") { true } else { false } }
        store.loadCatalog("s", database: nil)
        await waitFor { tables(store) == ["orders"] }
        await waitFor { driver.state.withLock { $0.open } == 0 }
        return store
    }

    private func tables(_ store: ConnectionStore) -> [String]? {
        guard case .loaded(let catalog)? = store.catalog("s", database: nil) else { return nil }
        return catalog.flatMap(\.children).map(\.name)
    }

    private var ran: [String] { driver.state.withLock { $0.ran } }

    private func sheet(_ store: ConnectionStore, closed: @escaping () -> Void) -> TableDuplicateModel {
        let model = TableDuplicateModel(table: orders, place: "", parts: [.foreignKeys, .triggers])
        model.confirm = { _, _ in
            Issue.record("asked")
            return false
        }
        model.perform = { [unowned model] in
            try await store.duplicate(
                "s", database: nil, table: orders, as: $0, confirm: { await model.goesOn(despite: $0) }, willSend: $1)
        }
        model.onClose = closed
        return model
    }

    @Test func theCopyIsInTheTreeAtOnce() async throws {
        let store = await store()
        try await store.duplicate(
            "s", database: nil, table: orders, as: .init(name: "orders_copy", includesRows: true), confirm: { _ in false })
        #expect(tables(store) == ["orders", "orders_copy"])
        #expect(ran == ["setup", "create", "finish"])
        await waitFor { driver.state.withLock { $0.open } == 0 }
        #expect(tables(store) == ["orders", "orders_copy"])
    }

    /// Its row is found by the path it has in the tree.
    @Test func theCopyIsSelected() async throws {
        let store = await store()
        let model = ConnectionsPanelModel(store: store)
        try await store.duplicate(
            "s", database: nil, table: orders, as: .init(name: "orders_copy", includesRows: true), confirm: { _ in false })
        model.showTable("orders_copy", "s", database: nil, schema: "shop")
        #expect(model.selectedRow?.name == "orders_copy")
    }

    @Test func aWarningIsAskedAboutBeforeAnythingIsMade() async {
        let store = await store()
        driver.state.withLock { $0.warning = "reader@% reads it." }
        var (asked, closed) = ([String](), 0)
        let model = sheet(store) { closed += 1 }
        model.confirm = {
            asked.append("\($0) \($1)")
            // No, then yes.
            return asked.count > 1
        }
        model.run()
        await waitFor { asked.count == 1 && model.phase == .asking }
        #expect(asked == ["Duplicate “orders” as “orders_copy”? orders_copy: reader@% reads it."])
        // It stays, to choose another name.
        #expect(ran.isEmpty && closed == 0 && model.failure == nil)
        await waitFor { driver.state.withLock { $0.open } == 0 }
        model.run()
        await waitFor { closed == 1 }
        #expect(asked.count == 2 && ran == ["setup", "create", "finish"])
    }

    /// `create` that failed made nothing: a table of that name is another's.
    @Test func aTableThatWasThereIsNeverDropped() async {
        let store = await store()
        driver.state.withLock { $0.failures["create"] = DatabaseError(kind: .query, message: "exists") }
        let model = sheet(store) { Issue.record("closed") }
        model.run()
        await waitFor { model.failure == "exists" }
        #expect(ran == ["setup", "create"] && model.canRun)
        #expect(tables(store) == ["orders"])
    }

    /// Stopped just as it was done, it was made all the same.
    @Test func aCopyMadeAsItWasStoppedIsDropped() async {
        let store = await store()
        driver.state.withLock {
            $0.failures["create"] = DatabaseError(kind: .canceled, message: "stopped", resultsBefore: [QueryResult()])
        }
        await #expect(throws: DatabaseError.self) {
            try await store.duplicate("s", database: nil, table: orders, as: .init(name: "c", includesRows: true), confirm: { _ in false })
        }
        #expect(ran == ["setup", "create", "undo"])
    }

    @Test func anUnfinishedCopyIsDroppedAndOneThatCannotBeIsTold() async {
        let store = await store()
        driver.state.withLock { $0.failures["finish"] = DatabaseError(kind: .query, message: "full") }
        let model = sheet(store) { Issue.record("closed") }
        model.run()
        await waitFor { model.failure == "full" }
        #expect(ran == ["setup", "create", "finish", "undo"])
        #expect(tables(store) == ["orders"])

        driver.state.withLock { $0.failures["undo"] = DatabaseError(kind: .query, message: "no") }
        model.run()
        await waitFor { model.failure == "full\nThe unfinished copy could not be removed, and may still be there." }
        await waitFor { driver.state.withLock { $0.open } == 0 }
    }

    @Test func cancelingStopsItAndTakesTheCopyAway() async {
        let store = await store()
        driver.state.withLock { $0.waitsOn = "finish" }
        var closed = 0
        let model = sheet(store) { closed += 1 }
        model.run()
        await waitFor { ran.contains("finish") }
        model.cancel()
        #expect(model.phase == .stopping && closed == 0)
        await waitFor { closed == 1 }
        #expect(ran.last == "undo" && tables(store) == ["orders"])
        await waitFor { driver.state.withLock { $0.open } == 0 }
    }

    @Test func theSheetStartsWithAFreeNameAndNothingChecked() {
        let model = TableDuplicateModel(
            table: CatalogObject(kind: .table, name: "Orders"), place: "", parts: [.foreignKeys, .triggers, .rowSecurity],
            taken: ["orders", "orders_copy"])
        #expect(model.parts == [.foreignKeys, .rowSecurity])
        #expect(model.copy == TableDuplicate(name: "Orders_copy_2", includesRows: false))
        model.binding(.foreignKeys).wrappedValue = true
        model.name = " mine "
        model.includesRows = true
        #expect(model.copy == TableDuplicate(name: "mine", includesRows: true, parts: [.foreignKeys]))
        model.name = " "
        #expect(!model.showsProblems)
        model.run()
        #expect(model.showsProblems && model.nameProblem != nil && model.phase == .asking)
        let long = TableDuplicate.freeName(for: String(repeating: "é", count: 40)) { _ in false }
        #expect(long == String(repeating: "é", count: 29) + "_copy")
    }
}
