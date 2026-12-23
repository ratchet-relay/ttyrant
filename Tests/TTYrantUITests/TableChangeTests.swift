import DatabaseDriver
import Foundation
import MySQLDriver
import os
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// A server with one table, `orders`, until something is run on it.
private final class Server: Sendable {
    struct State {
        var ran: [String] = []
        var open = 0
        /// Every connection there has been.
        var opened = 0
        var cancels = 0
        /// Cancels that come too early, and are lost.
        var deafTo = 0
        var isStopped = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())
}

private struct ServerDriver: DatabaseDriver {
    let id = "server"
    let name = "Server"
    let dialect = SQLDialect(keywords: [])
    let connectionFields: [ConnectionField] = []
    let databaseField: String? = "db"
    let server: Server
    var connectDelay: Duration = .zero
    /// What running a statement does: nothing, wait to be stopped, or fail.
    var waits = false
    var failure: DatabaseError?

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        // As the real ones do, it connects whether or not it is canceled.
        await Task.detached { [connectDelay] in try? await Task.sleep(for: connectDelay) }.value
        server.state.withLock {
            $0.open += 1
            $0.opened += 1
        }
        return Connection(driver: self, database: settings["db"] ?? "app")
    }

    struct Connection: DatabaseConnection {
        let driver: ServerDriver
        let summary = "Server"
        let database: String?
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            if let failure = driver.failure { throw failure }
            while driver.waits {
                if driver.server.state.withLock({ $0.isStopped }) { throw DatabaseError(kind: .canceled, message: "stopped") }
                try? await Task.sleep(for: .milliseconds(5))
            }
            driver.server.state.withLock { $0.ran.append("\(database ?? ""): \(sql)") }
            return []
        }
        func cancel() {
            driver.server.state.withLock {
                $0.cancels += 1
                if $0.cancels > $0.deafTo { $0.isStopped = true }
            }
        }
        func databases() async throws -> [String] { ["app", "other"] }
        func catalog() async throws -> [CatalogNode] {
            let isThere = driver.server.state.withLock { $0.ran.isEmpty }
            return [CatalogNode(name: "shop", kind: "schema", children: isThere ? [CatalogNode(name: "orders", kind: "table")] : [])]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String {
            if let failure = driver.failure { throw failure }
            return "create table \(object.schema ?? "").\(object.name) ();\n"
        }
        func close() async { driver.server.state.withLock { $0.open -= 1 } }
    }
}

@Suite struct TableChangeStatementTests {
    private let orders = CatalogObject(kind: .table, schema: "shop", name: "Orders")

    @Test func postgresTakesItsOptionsInOrder() {
        let driver = PostgresDriver()
        #expect(TableChange.truncate.sql(orders, options: [], driver: driver) == #"TRUNCATE TABLE shop."Orders""#)
        #expect(
            TableChange.truncate.sql(orders, options: [.cascade, .restartIdentity], driver: driver)
                == #"TRUNCATE TABLE shop."Orders" RESTART IDENTITY CASCADE"#)
        #expect(TableChange.drop.sql(orders, options: [.cascade], driver: driver) == #"DROP TABLE shop."Orders" CASCADE"#)
        let foreign = CatalogObject(kind: .foreignTable, schema: "shop", name: "far")
        #expect(TableChange.drop.sql(foreign, options: [], driver: driver) == "DROP FOREIGN TABLE shop.far")
    }

    @Test func viewsAreDroppedAndRefreshedByTheirKind() {
        let driver = PostgresDriver()
        let view = CatalogObject(kind: .view, schema: "shop", name: "late")
        let kept = CatalogObject(kind: .materializedView, schema: "shop", name: "Sums")
        #expect(TableChange.drop.sql(view, options: [.cascade], driver: driver) == "DROP VIEW shop.late CASCADE")
        #expect(TableChange.drop.sql(kept, options: [], driver: driver) == #"DROP MATERIALIZED VIEW shop."Sums""#)
        #expect(TableChange.refresh.sql(kept, options: [], driver: driver) == #"REFRESH MATERIALIZED VIEW shop."Sums""#)
        #expect(
            TableChange.refresh.sql(kept, options: [.concurrently, .cascade], driver: driver)
                == #"REFRESH MATERIALIZED VIEW CONCURRENTLY shop."Sums""#)
        #expect(TableChange.drop.sql(CatalogObject(kind: .view, name: "v"), options: [.cascade], driver: MySQLDriver()) == "DROP VIEW v")
        #expect(TableChange.choices(for: .view) == [.drop] && TableChange.choices(for: .function) == [.drop])
    }

    /// An option the driver does not have is not offered, and not written.
    @Test func mySQLHasNoOptions() {
        let driver = MySQLDriver()
        let table = CatalogObject(kind: .table, name: "Order `Lines")
        #expect(TableChange.allCases.allSatisfy { $0.options(of: driver).isEmpty })
        #expect(TableChange.truncate.sql(table, options: [.cascade], driver: driver) == "TRUNCATE TABLE `Order ``Lines`")
        #expect(TableChange.drop.sql(table, options: [.cascade], driver: driver) == "DROP TABLE `Order ``Lines`")
    }
}

@MainActor
@Suite struct TableChangeTests {
    private let server = Server()
    private let orders = CatalogObject(kind: .table, schema: "shop", name: "orders")

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    /// A store with the `app` database's tree showing.
    private func store(_ driver: ServerDriver) async -> ConnectionStore {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: [:]))
        store.connect("s")
        await waitFor { if case .connected = store.state("s") { true } else { false } }
        store.loadCatalog("s", database: "app")
        await waitFor { tables(store) == ["orders"] }
        await waitFor { open == 0 }
        return store
    }

    private func tables(_ store: ConnectionStore) -> [String]? {
        guard case .loaded(let catalog)? = store.catalog("s", database: "app") else { return nil }
        return catalog.flatMap(\.children).map(\.name)
    }

    private var ran: [String] { server.state.withLock { $0.ran } }
    private var open: Int { server.state.withLock { $0.open } }
    private var opened: Int { server.state.withLock { $0.opened } }

    private func sheet(_ store: ConnectionStore, _ driver: ServerDriver, closed: @escaping () -> Void) -> TableChangeModel {
        let model = TableChangeModel(change: .drop, table: orders, place: "", driver: driver)
        model.perform = { try await store.change("s", database: "app", sql: $0, willSend: $1) }
        model.onClose = closed
        return model
    }

    @Test func nothingRunsWithoutTheExactName() async {
        let driver = ServerDriver(server: server)
        let store = await store(driver)
        var closed = 0
        let model = sheet(store, driver) { closed += 1 }
        for name in ["", "order", "Orders", "orders ", " orders", "shop.orders"] {
            model.typedName = name
            #expect(!model.canRun)
            model.run()
            #expect(model.phase == .asking)
        }
        model.typedName = "orders"
        model.run()
        // A second click while it runs does nothing.
        model.run()
        await waitFor { closed == 1 }
        #expect(ran == ["app: DROP TABLE shop.orders"])
        // The tree follows, and nothing is left connected.
        await waitFor { tables(store) == [] }
        await waitFor { open == 0 }
    }

    /// Nothing is lost by it, so no name is asked for.
    @Test func refreshingAViewNeedsNoName() async {
        let driver = ServerDriver(server: server)
        let store = await store(driver)
        let view = CatalogObject(kind: .materializedView, schema: "shop", name: "sums")
        let model = TableChangeModel(change: .refresh, table: view, place: "", driver: driver)
        model.perform = { try await store.change("s", database: "app", sql: $0, willSend: $1) }
        var closed = 0
        model.onClose = { closed += 1 }
        #expect(model.canRun)
        model.run()
        await waitFor { closed == 1 }
        #expect(ran == ["app: REFRESH MATERIALIZED VIEW shop.sums"])
        await waitFor { open == 0 }
    }

    @Test func aRefusalStaysOnTheSheet() async {
        let driver = ServerDriver(server: server, failure: DatabaseError(kind: .query, message: "no", hint: "Use CASCADE."))
        let store = await store(driver)
        let model = sheet(store, driver) { Issue.record("closed") }
        model.typedName = "orders"
        model.run()
        await waitFor { model.failure == "no\nUse CASCADE." }
        #expect(model.canRun)
        #expect(tables(store) == ["orders"])
        await waitFor { open == 0 }
    }

    /// Given up on before the statement is sent, it never is.
    @Test func cancelingWhileItConnectsRunsNothing() async {
        let quick = ServerDriver(server: server)
        let slow = ServerDriver(server: server, connectDelay: .milliseconds(100))
        let store = await store(slow)
        var closed = 0
        let model = sheet(store, quick) { closed += 1 }
        let before = opened
        model.typedName = "orders"
        model.run()
        #expect(model.phase == .connecting)
        model.cancel()
        #expect(closed == 1)
        // It connects all the same, and closes that with nothing sent.
        await waitFor { opened == before + 1 && open == 0 }
        #expect(ran.isEmpty)
        #expect(closed == 1)
    }

    /// The sheet waits to hear that it stopped, and a cancel the connection
    /// did not hear is sent again.
    @Test func cancelingWhileItRunsStopsIt() async {
        server.state.withLock { $0.deafTo = 1 }
        let driver = ServerDriver(server: server, waits: true)
        let store = await store(driver)
        var closed = 0
        let model = sheet(store, driver) { closed += 1 }
        model.typedName = "orders"
        model.run()
        await waitFor { model.phase == .running }
        model.cancel()
        #expect(model.phase == .stopping && closed == 0)
        await waitFor { closed == 1 }
        // The one not heard and one more; others may follow until the statement ends.
        #expect(ran.isEmpty && server.state.withLock { $0.cancels } >= 2)
        #expect(tables(store) == ["orders"])
        await waitFor { open == 0 }
    }

    /// A tree turned off while a statement runs stays off.
    @Test func aDatabaseClosedMeanwhileStaysClosed() async throws {
        let store = await store(ServerDriver(server: server))
        try await store.change("s", database: "app", sql: "x") { store.closeDatabase("s", "app") }
        await waitFor { open == 0 }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(store.catalog("s", database: "app") == nil)
    }

    @Test func ddlIsReadOnTheTablesDatabase() async throws {
        let store = await store(ServerDriver(server: server))
        #expect(try await store.ddl("s", database: "app", for: orders) == "create table shop.orders ();\n")
        #expect(open == 0)
        await #expect(throws: DatabaseError.self) { try await store.ddl("gone", database: nil, for: orders) }
    }

    @Test func aFunctionIsDroppedByItsWholeSignature() {
        let sum = CatalogObject(kind: .function, schema: "shop", name: "Sum", signature: "a integer, b text[]")
        let (postgres, mysql) = (PostgresDriver(), MySQLDriver())
        #expect(TableChange.drop.sql(sum, options: [.cascade], driver: postgres)
            == #"DROP FUNCTION shop."Sum"(a integer, b text[]) CASCADE"#)
        let tidy = CatalogObject(kind: .procedure, name: "tidy", signature: "a int")
        #expect(TableChange.drop.sql(tidy, options: [], driver: mysql) == "DROP PROCEDURE tidy")
        let model = TableChangeModel(change: .drop, table: sum, place: "", driver: postgres)
        #expect(model.title == "Sum(a integer, b text[])" && model.noun == "function")
        model.typedName = "Sum"
        #expect(model.canRun)
    }

    @Test func theServersOwnTablesAreNotOffered() {
        let store = ConnectionStore(registry: DriverRegistry([PostgresDriver(), MySQLDriver()]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "p", name: "P", driver: "postgres", values: [:]))
        store.save(SavedConnection(id: "m", name: "M", driver: "mysql", values: [:]))
        let model = ConnectionsPanelModel(store: store)
        #expect(model.canChangeTables(database: "postgres", schema: "public", on: "p"))
        #expect(!model.canChangeTables(database: "postgres", schema: "pg_catalog", on: "p"))
        // A name that is MySQL's own is anybody's on Postgres.
        #expect(model.canChangeTables(database: "mysql", schema: "public", on: "p"))
        #expect(model.canChangeTables(database: "app", schema: nil, on: "m"))
        for database in ["mysql", "sys", "performance_schema", "information_schema", "INFORMATION_SCHEMA"] {
            #expect(!model.canChangeTables(database: database, schema: nil, on: "m"))
        }
        #expect(!model.canChangeTables(database: nil, schema: nil, on: "gone"))
    }
}
