import DatabaseDriver
import Foundation
import MySQLDriver
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// A server that refuses what a real one does: connecting to a database that
/// is not there, making one twice, and dropping one somebody is on.
private struct ServerDriver: DatabaseDriver {
    struct State {
        var databases = ["app", "other", "postgres"]
        var sessions: [String] = []
        var ran: [String] = []
        var waits = false
        var isStopped = false
        /// What every connection is refused with.
        var refusal: DatabaseError?
        var connects = 0
        var cannotList = false
        var refusesDrops = false
        /// What the connection says of a new database.
        var warning: String?
        /// Holds what a list read on `app` found until it is false.
        var holdsList = false
    }
    let id = "server"
    let name = "Server"
    let dialect = SQLDialect(keywords: [])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    var serverDatabase: String? = "postgres"
    let capabilities = DriverCapabilities(
        databaseOptions: [.init(id: "charset", label: "Character Set"), .init(id: "collation", label: "Collation")])
    let state = OSAllocatedUnfairLock(initialState: State())

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        let database = settings["db"] ?? ""
        try state.withLock {
            $0.connects += 1
            if let refusal = $0.refusal { throw refusal }
            guard database.isEmpty || $0.databases.contains(database) else {
                var error = DatabaseError(kind: .connection, message: "no database \(database)")
                error.refusesOnlyDatabase = true
                throw error
            }
            $0.sessions.append(database)
        }
        return Connection(state: state, database: database)
    }

    struct Connection: DatabaseConnection {
        let state: OSAllocatedUnfairLock<State>
        let summary = "Server"
        let database: String?
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            while state.withLock({ $0.waits }) {
                if state.withLock({ $0.isStopped }) { throw DatabaseError(kind: .canceled, message: "stopped") }
                try? await Task.sleep(for: .milliseconds(5))
            }
            try state.withLock {
                $0.ran.append("\(database ?? ""): \(sql)")
                let name = sql.split(separator: " ").last.map(String.init) ?? ""
                if sql.hasPrefix("CREATE") {
                    guard !$0.databases.contains(name) else { throw DatabaseError(kind: .query, message: "taken") }
                    $0.databases = ($0.databases + [name]).sorted()
                } else {
                    guard !$0.sessions.contains(name), !$0.refusesDrops else { throw DatabaseError(kind: .query, message: "in use") }
                    $0.databases.removeAll { $0 == name }
                }
            }
            return []
        }
        func cancel() { state.withLock { $0.isStopped = true } }
        func databases() async throws -> [String] {
            let found = state.withLock { $0 }
            if found.cannotList { throw DatabaseError(kind: .canceled, message: "stopped") }
            while database == "app", state.withLock({ $0.holdsList }) { try? await Task.sleep(for: .milliseconds(5)) }
            return found.databases
        }
        func catalog() async throws -> [CatalogNode] { [] }
        func warning(creatingDatabase name: String) async throws -> String? {
            state.withLock { $0.warning.map { "\(name): \($0)" } }
        }
        func databaseChoices() async throws -> [String: [ColumnChoices.TableOption.Value]] {
            [
                "charset": [.init("latin1", sets: ["collation": "latin1_ci"]), .init("utf8"), .init("binary")],
                "collation": [
                    .init("latin1_ci", sets: ["charset": "latin1"]), .init("utf8_ci", sets: ["charset": "utf8"]), .init("any"),
                ],
            ]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {
            state.withLock { state in
                if let place = state.sessions.firstIndex(of: database ?? "") { state.sessions.remove(at: place) }
            }
        }
    }
}

/// A query tab connected to a database.
@MainActor
private final class Tab: SavedConnectionUser {
    let savedConnectionID: String? = "s"
    var connectedDatabase: String?
    let state: OSAllocatedUnfairLock<ServerDriver.State>
    init(on database: String, _ driver: ServerDriver) {
        connectedDatabase = database
        state = driver.state
        state.withLock { $0.sessions.append(database) }
    }
    func stopAdvice(on connection: String, database: String?) -> Task<Void, Never>? { nil }
    /// As a real one, it takes a moment to close.
    func letGoOfConnection() -> Task<Void, Never>? {
        guard let database = connectedDatabase else { return nil }
        connectedDatabase = nil
        return Task {
            try? await Task.sleep(for: .milliseconds(50))
            state.withLock { $0.sessions.removeAll { $0 == database } }
        }
    }
}

@MainActor
@Suite struct DatabaseChangeTests {
    private func waitFor(_ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    private func store(_ driver: ServerDriver, saved: String = "app", connects: Bool = true) async -> ConnectionStore {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: ["db": saved]))
        guard connects else { return store }
        store.connect("s")
        // The list is there before the connection it was read on is closed,
        // which is a session on `app` until then.
        await waitFor { listed(store) != nil && driver.state.withLock { $0.sessions.isEmpty } }
        return store
    }

    private func listed(_ store: ConnectionStore) -> [String]? {
        if case .connected(_, let databases, _) = store.state("s") { databases } else { nil }
    }

    @Test func aNewDatabaseIsListedAndSelected() async throws {
        let driver = ServerDriver()
        let store = await store(driver)
        let name = try await store.createDatabase("s", named: "new", confirm: { _ in false })
        #expect(name == "new")
        #expect(listed(store) == ["app", "new", "other", "postgres"])
        let panel = ConnectionsPanelModel(store: store)
        panel.showDatabase(name, on: "s")
        #expect(panel.selectedRow?.name == "new")
        #expect(driver.state.withLock { $0.sessions.isEmpty && $0.ran == ["postgres: CREATE DATABASE new"] })
    }

    /// The one the settings name is the one that is missing.
    @Test func oneCanBeMadeWhileTheConnectionCannotOpen() async throws {
        let driver = ServerDriver()
        let store = await store(driver, saved: "gone", connects: false)
        store.connect("s")
        await waitFor { if case .failed = store.state("s") { true } else { false } }
        #expect(try await store.createDatabase("s", named: "gone", confirm: { _ in false }) == nil)
        ConnectionsPanelModel(store: store).showDatabase(nil, on: "s")
        await waitFor { listed(store)?.contains("gone") == true }
    }

    @Test func tabsLetGoBeforeADropAndOthersStay() async throws {
        let driver = ServerDriver()
        let store = await store(driver)
        let (on, beside) = (Tab(on: "app", driver), Tab(on: "other", driver))
        store.register(on)
        store.register(beside)
        store.loadCatalog("s", database: "app")
        await waitFor { store.catalog("s", database: "app") == .loaded([]) }
        try await store.dropDatabase("s", named: "app")
        #expect(on.connectedDatabase == nil && beside.connectedDatabase == "other")
        // Still on, though the connection's own database is what went.
        #expect(listed(store) == ["other", "postgres"])
        #expect(store.catalog("s", database: "app") == nil)
        #expect(driver.state.withLock { $0.sessions } == ["other"])
    }

    @Test func aRefusedDropLeavesTheTreeAsItWas() async throws {
        let driver = ServerDriver()
        let store = await store(driver)
        // Somebody else's.
        driver.state.withLock { $0.sessions = ["app"] }
        await #expect(throws: DatabaseError.self) { try await store.dropDatabase("s", named: "app") }
        #expect(listed(store) == ["app", "other", "postgres"])
        #expect(driver.state.withLock { $0.sessions } == ["app"])
    }

    @Test func aFailedDropSaysThatTheTabsWereDisconnected() async throws {
        let driver = ServerDriver()
        let store = await store(driver)
        let tab = Tab(on: "app", driver)
        store.register(tab)
        driver.state.withLock { $0.databases.append("beside") }
        // Somebody else's, and no tab of the app's.
        let other = try await driver.connect(ConnectionSettings(["db": "beside"]))
        let error = await #expect(throws: DatabaseError.self) { try await store.dropDatabase("s", named: "beside") }
        #expect(error?.message == "in use" && tab.connectedDatabase == "app")
        await other.close()

        driver.state.withLock { $0.refusesDrops = true }
        let told = await #expect(throws: DatabaseError.self) { try await store.dropDatabase("s", named: "app") }
        #expect(told?.message == "in use\nThe query tabs on “app” were disconnected.")
    }

    /// As when a cancel comes just after the statement is done.
    @Test func aChangeShowsWhenTheListCannotBeReadAfterIt() async throws {
        let driver = ServerDriver()
        let store = await store(driver)
        driver.state.withLock { $0.cannotList = true }
        #expect(try await store.createDatabase("s", named: "new", confirm: { _ in false }) == "new")
        #expect(listed(store) == ["app", "new", "other", "postgres"])
        try await store.dropDatabase("s", named: "app")
        #expect(listed(store) == ["new", "other", "postgres"])
    }

    @Test func aChangeShowsWhenTheConnectionWasStillOpening() async throws {
        let driver = ServerDriver()
        let store = await store(driver, connects: false)
        driver.state.withLock { $0.holdsList = true }
        store.connect("s")
        await waitFor { driver.state.withLock { $0.sessions } == ["app"] }
        #expect(try await store.createDatabase("s", named: "new", confirm: { _ in false }) == nil)
        driver.state.withLock { $0.holdsList = false }
        await waitFor { listed(store) == ["app", "new", "other", "postgres"] }
    }

    @Test func onlyAMissingDatabaseIsAReasonToTryAnother() async throws {
        let driver = ServerDriver()
        let store = await store(driver)
        driver.state.withLock { $0.databases = ["app", "other"] }
        #expect(try await store.createDatabase("s", named: "new", confirm: { _ in false }) == "new")
        #expect(driver.state.withLock { $0.ran } == ["app: CREATE DATABASE new"])
        driver.state.withLock {
            $0.refusal = DatabaseError(kind: .connection, message: "wrong password")
            $0.connects = 0
        }
        await #expect(throws: DatabaseError.self) { try await store.createDatabase("s", named: "newer", confirm: { _ in false }) }
        #expect(driver.state.withLock { $0.connects } == 1)
    }

    /// Without one every server has, as on MySQL, it connects to none.
    @Test func noDatabaseIsNamedWhereNoneIsNeeded() async throws {
        let driver = ServerDriver(serverDatabase: nil)
        let store = await store(driver)
        try await store.dropDatabase("s", named: "app")
        #expect(driver.state.withLock { $0.ran } == [": DROP DATABASE app"])
    }

    @Test func theSheetNeedsANameAndTheExactOneToDrop() async {
        let driver = ServerDriver()
        let create = DatabaseChangeModel(change: .create, place: "", driver: driver)
        #expect(!create.canRun && create.sql == nil && create.nameProblem == nil)
        create.typedName = " new "
        #expect(create.canRun && create.sql == "CREATE DATABASE new")

        let drop = DatabaseChangeModel(change: .drop("app"), place: "", driver: driver, isSavedWithConnection: true)
        var ran = 0
        drop.perform = { _, _, _ in ran += 1 }
        for name in ["", "App", "app ", "ap"] {
            drop.typedName = name
            drop.run()
            #expect(!drop.canRun && drop.phase == .asking)
        }
        drop.typedName = "app"
        drop.run()
        await waitFor { ran == 1 }
        #expect(drop.sql == "DROP DATABASE app" && drop.isSavedWithConnection)
    }

    @Test func optionsBringWhatGoesWithThem() async throws {
        let driver = MySQLDriver()
        let store = await store(ServerDriver())
        let model = DatabaseChangeModel(change: .create, place: "", driver: driver)
        #expect(model.options.map(\.id) == ["charset", "collation"])
        model.readChoices = { try await store.databaseChoices("s") }
        await model.loadChoices()
        model.typedName = "new"
        #expect(model.sql == "CREATE DATABASE new")
        model.set("collation", to: "utf8_ci")
        #expect(model.chosen == ["charset": "utf8", "collation": "utf8_ci"])
        model.set("charset", to: "latin1")
        #expect(model.sql == "CREATE DATABASE new CHARACTER SET latin1 COLLATE latin1_ci")
        // The collation is of another set; one that goes with any would stay.
        model.set("charset", to: "utf8")
        #expect(model.chosen == ["charset": "utf8"])
        model.set("collation", to: "any")
        model.set("charset", to: "binary")
        #expect(model.chosen == ["charset": "binary", "collation": "any"])
        // Typed, and in no list.
        model.set("collation", to: " odd one ")
        #expect(model.sql?.hasSuffix("COLLATE `odd one`") == true)

        let failing = DatabaseChangeModel(change: .create, place: "", driver: driver)
        failing.readChoices = { throw DatabaseError(kind: .query, message: "no") }
        await failing.loadChoices()
        failing.typedName = "new"
        #expect(failing.hasNoChoices && failing.canRun)
    }

    @Test func aWarningIsAskedAboutBeforeTheDatabaseIsMade() async {
        let driver = ServerDriver()
        let store = await store(driver)
        driver.state.withLock { $0.warning = "reader@% reads it." }
        var (asked, closed) = ([String](), 0)
        let model = DatabaseChangeModel(change: .create, place: "", driver: driver)
        model.confirm = {
            asked.append("\($0) \($1)")
            // No, then yes.
            return asked.count > 1
        }
        model.perform = { [unowned model] name, options, willSend in
            _ = try await store.createDatabase(
                "s", named: name, options: options, confirm: { await model.goesOn(despite: $0) }, willSend: willSend)
        }
        model.onClose = { closed += 1 }
        model.typedName = "new"
        model.run()
        await waitFor { asked.count == 1 && model.phase == .asking }
        #expect(asked == ["Create “new”? new: reader@% reads it."])
        // It stays, to choose another name.
        #expect(closed == 0 && model.failure == nil)
        #expect(driver.state.withLock { $0.ran.isEmpty && $0.sessions.isEmpty })
        model.run()
        await waitFor { closed == 1 }
        #expect(asked.count == 2 && listed(store) == ["app", "new", "other", "postgres"])
    }

    @Test func aFailureStaysOnTheSheetAndCancelStopsIt() async {
        let driver = ServerDriver()
        let store = await store(driver)
        let model = DatabaseChangeModel(change: .create, place: "", driver: driver)
        var closed = 0
        model.perform = { _ = try await store.createDatabase("s", named: $0, options: $1, confirm: { _ in false }, willSend: $2) }
        model.onClose = { closed += 1 }
        model.typedName = "app"
        model.run()
        await waitFor { model.failure == "taken" }
        #expect(closed == 0 && model.phase == .asking)

        driver.state.withLock { $0.waits = true }
        model.typedName = "new"
        model.run()
        await waitFor { model.phase == .running }
        model.cancel()
        #expect(model.phase == .stopping && closed == 0)
        await waitFor { closed == 1 }
        #expect(listed(store) == ["app", "other", "postgres"])
    }
}
