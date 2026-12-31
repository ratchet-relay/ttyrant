import AppKit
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
    var says: [ServerMessage] = []
    var failure: DatabaseError?
    var hasSaidAll = false
    var waits = false
    var isStopped = false
    var open = 0
}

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

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] { [] }
        func maintain(_ sql: String, onMessage: @escaping @Sendable (ServerMessage) -> Void) async throws {
            state.withLock { $0.ran.append(sql) }
            state.withLock { $0.says }.forEach(onMessage)
            state.withLock { $0.hasSaidAll = true }
            while state.withLock({ $0.waits }) {
                if state.withLock({ $0.isStopped }) { throw DatabaseError(kind: .canceled, message: "stopped") }
                try? await Task.sleep(for: .milliseconds(5))
            }
            if let failure = state.withLock({ $0.failure }) { throw failure }
        }
        func cancel() { state.withLock { $0.isStopped = true } }
        func catalog() async throws -> [CatalogNode] { [] }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
            TableDuplicateScript(create: "")
        }
        func close() async { state.withLock { $0.open -= 1 } }
    }
}

@MainActor
@Suite struct TableMaintenanceTests {
    private let driver = ServerDriver()

    private func waitFor(_ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    /// A sheet's model on a saved connection, and how often it closed.
    private func model() -> (TableMaintenanceModel, closed: () -> Int) {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: [:]))
        let model = TableMaintenanceModel(
            maintenance: .init("Vacuum", variant: "Full", statement: "VACUUM (FULL)"),
            table: CatalogObject(kind: .table, schema: "shop", name: "orders"), place: "On S", dialect: driver.dialect)
        model.perform = { willSend, onMessage in
            try await store.maintain("s", database: nil, sql: model.sql, willSend: willSend, onMessage: onMessage)
        }
        var closed = 0
        model.onClose = { closed += 1 }
        return (model, { closed })
    }

    @Test func itSaysWhatOfTheTableItIsDoneTo() {
        let model = TableMaintenanceModel(
            maintenance: .init("Rebuild", object: "Indexes", statement: "ALTER INDEX ALL ON", end: " REBUILD"),
            table: CatalogObject(kind: .table, schema: "shop", name: "orders"), place: "On S", dialect: driver.dialect)
        #expect(model.title == "Rebuild Indexes of “orders”" && model.sql == "ALTER INDEX ALL ON shop.orders REBUILD")
    }

    @Test func itReportsAllTheServerSaidInOrder() async {
        // Each takes a turn on the main thread, as each look of `waitUntil` does: fewer than its 100 looks.
        driver.state.withLock { $0.says = (1...50).map { ServerMessage(text: "INFO: \($0)") } }
        let (model, closed) = model()
        #expect(model.title == "Vacuum “orders” (Full)" && !model.isOver)
        model.run()
        await waitFor { model.isOver }
        #expect(model.phase == .succeeded && model.elapsed != nil && model.started != nil && model.ended != nil)
        #expect(model.report == (["VACUUM (FULL) shop.orders"] + (1...50).map { "INFO: \($0)" }).joined(separator: "\n\n"))
        #expect(driver.state.withLock { $0.ran } == ["VACUUM (FULL) shop.orders"] && driver.state.withLock { $0.open } == 0)
        // It stays until it is read.
        #expect(closed() == 0)
        model.cancel()
        #expect(closed() == 1)
    }

    /// Each turn of a busy main thread can take long, so many messages must not take one each.
    @Test func messagesThatWaitAreHandedOverTogether() async throws {
        driver.state.withLock { $0.says = (1...200).map { ServerMessage(text: "\($0)") } }
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: [:]))
        var turn = 0
        let others = Task {
            while !Task.isCancelled {
                turn += 1
                await Task.yield()
            }
        }
        defer { others.cancel() }
        var heard: [String] = []
        var turns: Set<Int> = []
        try await store.maintain("s", database: nil, sql: "VACUUM") { message in
            // Holds the main thread at the first one until all the others wait.
            while !driver.state.withLock({ $0.hasSaidAll }) { usleep(100) }
            heard.append(message.text)
            turns.insert(turn)
        }
        #expect(heard == (1...200).map(String.init))
        // The first ones, and all that came while those were handed over.
        #expect(turns.count <= 2)
    }

    @Test(arguments: [
        (ServerMessage.Level.warning, TableMaintenanceModel.Phase.warned), (.error, .failed),
    ])
    func whatTheServerSaysCountsWhenTheStatementEnds(level: ServerMessage.Level, phase: TableMaintenanceModel.Phase) async {
        driver.state.withLock { $0.says = [.init(level: level, text: "skipped"), .init(text: "done")] }
        let (model, _) = model()
        model.run()
        await waitFor { model.isOver }
        #expect(model.phase == phase)
    }

    /// Skipped is only what it is when nothing else was done.
    @Test(arguments: [
        ([ServerMessage.Level.denied], TableMaintenanceModel.Phase.denied), ([.denied, .denied], .denied),
        ([.info, .denied], .warned), ([.denied, .warning], .warned), ([.denied, .error], .failed), ([], .succeeded),
    ])
    func aTableSkippedForLackOfPermissionIsNotDone(levels: [ServerMessage.Level], phase: TableMaintenanceModel.Phase) async {
        driver.state.withLock { $0.says = levels.map { .init(level: $0, text: "said") } }
        let (model, closed) = model()
        model.run()
        await waitFor { model.isOver }
        #expect(model.phase == phase && closed() == 0)
        model.cancel()
        #expect(closed() == 1)
    }

    @Test func anErrorIsShownAfterWhatCameBeforeIt() async {
        driver.state.withLock {
            $0.says = [.init(text: "INFO: vacuuming")]
            $0.failure = DatabaseError(kind: .query, message: "disk full", hint: "Buy one.")
        }
        let (model, closed) = model()
        model.run()
        await waitFor { model.isOver }
        #expect(model.phase == .failed && closed() == 0)
        #expect(model.report.hasSuffix("INFO: vacuuming\n\ndisk full\nBuy one."))
    }

    @Test func messagesShowWhileItRunsAndCancelStopsIt() async {
        driver.state.withLock {
            $0.says = [.init(text: "INFO: vacuuming")]
            $0.waits = true
        }
        let (model, closed) = model()
        model.run()
        await waitFor { !model.messages.isEmpty }
        #expect(model.phase == .running && closed() == 0)
        model.cancel()
        #expect(model.phase == .stopping)
        await waitFor { closed() == 1 }
        #expect(driver.state.withLock { $0.isStopped && $0.open == 0 })
    }

    /// Asked to stop too late: what it did is shown.
    @Test func oneThatWasDoneAnywayShowsItsResult() async {
        let (model, closed) = model()
        model.perform = { willSend, _ in
            willSend()
            while !Task.isCancelled { await Task.yield() }
        }
        model.run()
        await waitFor { model.phase == .running }
        model.cancel()
        await waitFor { model.isOver }
        #expect(model.phase == .succeeded && closed() == 0)
    }

    @Test func elapsedTimeIsToTheMillisecond() {
        #expect(TableMaintenanceSheet.seconds(.milliseconds(69)).hasSuffix("069s"))
    }
}
