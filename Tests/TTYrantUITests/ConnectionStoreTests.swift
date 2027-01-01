import DatabaseDriver
import Foundation
import MySQLDriver
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class MemorySecrets: SecretStore, @unchecked Sendable {
    struct Refused: Error {}
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var accountsRead: [String] = []
    private var isRefusing = false
    private var wasOnMain = false
    /// Held while the user has not answered macOS's prompt.
    let prompt = NSLock()

    var kept: [String: String] {
        get { lock.withLock { values } }
        set { lock.withLock { values = newValue } }
    }
    var reads: [String] { lock.withLock { accountsRead } }
    var wasUsedOnMain: Bool { lock.withLock { wasOnMain } }
    var refuses: Bool {
        get { lock.withLock { isRefusing } }
        set { lock.withLock { isRefusing = newValue } }
    }

    func secret(_ account: String) throws -> String? {
        let value = try lock.withLock {
            accountsRead.append(account)
            if Thread.isMainThread { wasOnMain = true }
            if isRefusing { throw Refused() }
            return values[account]
        }
        return prompt.withLock { value }
    }
    func setSecret(_ value: String?, for account: String) throws {
        try lock.withLock {
            if Thread.isMainThread { wasOnMain = true }
            if isRefusing { throw Refused() }
            values[account] = value.flatMap { $0.isEmpty ? nil : $0 }
        }
    }
}

/// Counts the fake connections that are open, and says what keeps them so.
private final class Ledger: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var why: String?
    var open: Int { lock.withLock { count } }
    var reason: String? {
        get { lock.withLock { why } }
        set { lock.withLock { why = newValue } }
    }
    func opened() { lock.withLock { count += 1 } }
    /// Connects that failed.
    private var failed = 0
    var tries: Int { lock.withLock { failed } }
    func tried() { lock.withLock { failed += 1 } }
    func closed() { lock.withLock { count -= 1 } }
}

private final class FakeConnection: DatabaseConnection, @unchecked Sendable {
    let summary: String
    let database: String?
    let ledger: Ledger
    private let lock = NSLock()
    private var isOpen = true
    let databases = ["app", "postgres", "scratch"]

    init(summary: String, database: String?, ledger: Ledger) {
        self.summary = summary
        self.database = database
        self.ledger = ledger
        ledger.opened()
    }

    func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] { [QueryResult(status: "SELECT 0")] }
    func cancel() {}
    func databases() async throws -> [String] { databases }
    func reasonToStayOpen() async -> String? { ledger.reason }
    /// A table named after the database it is in.
    func catalog() async throws -> [CatalogNode] {
        [
            CatalogNode(name: "public", kind: "schema", children: [CatalogNode(name: "t_\(database ?? "")", kind: "table")]),
            CatalogNode(name: "sales", kind: "schema"),
        ]
    }
    func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
    func ddl(for object: CatalogObject) async throws -> String { "" }
    func close() async {
        if lock.withLock({ () -> Bool in defer { isOpen = false }; return isOpen }) { ledger.closed() }
    }
}

/// Connects to anything but host `bad`, after `delay`. With `hasDatabases`
/// it is a server of databases, which has no database for a blank one.
private struct FakeDriver: DatabaseDriver {
    var delay: Duration = .zero
    var hasDatabases = false
    var hasSchemas = true
    var ledger = Ledger()
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: [])
    var connectionFields: [ConnectionField] {
        [ConnectionField(id: "host", label: "Host"), ConnectionField(id: "db", label: "Database"),
         ConnectionField(id: "password", label: "Password", kind: .secret)]
    }
    var databaseField: String? { hasDatabases ? "db" : nil }
    var serverDatabase: String? { hasDatabases ? "postgres" : nil }

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        try await Task.sleep(for: delay)
        if settings["host"] == "silent" {
            ledger.tried()
            var error = DatabaseError(kind: .connection, message: "no answer")
            error.wasWaitedFor = true
            throw error
        }
        if settings["host"] == "bad" { throw DatabaseError(kind: .connection, message: "no such host") }
        if hasDatabases, settings["db"] == nil { throw DatabaseError(kind: .connection, message: "database \"me\" does not exist") }
        return FakeConnection(
            summary: "\(settings["host"] ?? "?") with \(settings["password"] ?? "no password")",
            database: hasDatabases ? settings["db"] : nil, ledger: ledger)
    }
}

@MainActor
@Suite struct ConnectionStoreTests {
    private func store(_ driver: FakeDriver = FakeDriver()) -> (ConnectionStore, MemorySecrets) {
        let secrets = MemorySecrets()
        return (ConnectionStore(registry: DriverRegistry([driver, PostgresDriver()]), secrets: secrets, fileURL: nil), secrets)
    }

    private func settle(_ store: ConnectionStore, _ id: String, database: String? = nil) async {
        for _ in 0..<200 {
            if store.state(id) != .connecting, store.catalog(id, database: database) != .loading { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func tables(_ store: ConnectionStore, _ id: String, _ database: String?) -> [String] {
        guard case .loaded(let catalog)? = store.catalog(id, database: database) else { return [] }
        return catalog.flatMap(\.children).map(\.name)
    }

    @Test func aPasswordGoesToTheSecretStoreAndNotTheFile() async throws {
        let (store, secrets) = store()
        let connection = SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h", "password": "pw"])
        store.save(connection, secrets: ["password": "pw"])
        #expect(store.saved.connection("a")?.values == ["host": "h"])
        #expect(!String(decoding: store.saved.encoded(), as: UTF8.self).contains("pw"))
        store.flushSecrets()
        #expect(secrets.kept == ["a.password": "pw"])
        #expect(try await store.settings(for: "a")?.values == ["host": "h", "password": "pw"])
    }

    /// The file is its owner's alone: one left open to others is closed at
    /// start, and each save keeps it so.
    @Test func theFileIsReadableByItsOwnerOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("connections.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(SavedConnections().encoded()).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        func permissions() throws -> Int {
            try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }

        let store = ConnectionStore(registry: DriverRegistry([FakeDriver()]), secrets: MemorySecrets(), fileURL: url)
        store.start()
        #expect(try permissions() == 0o600)

        store.save(SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h"]))
        store.stop()
        #expect(SavedConnections(json: try Data(contentsOf: url)).connection("a") != nil)
        #expect(try permissions() == 0o600)
    }

    /// Editing without typing a password keeps the one there was.
    @Test func aSecretLeftAloneIsKept() {
        let (store, secrets) = store()
        store.save(SavedConnection(id: "a", name: "A", driver: "fake"), secrets: ["password": "pw"])
        store.save(SavedConnection(id: "a", name: "Renamed", driver: "fake"))
        store.flushSecrets()
        #expect(secrets.kept["a.password"] == "pw")
        store.save(SavedConnection(id: "a", name: "Renamed", driver: "fake"), secrets: ["password": ""])
        store.flushSecrets()
        #expect(secrets.kept["a.password"] == nil)
    }

    @Test func aPasswordInsideAURLIsNotWritten() {
        let (store, _) = store()
        store.save(SavedConnection(id: "p", name: "P", driver: "postgres", values: ["url": "postgresql://me:secret@db/app"]))
        #expect(store.saved.connection("p")?.values["url"] == "postgresql://me@db/app")
    }

    @Test func duplicatingCopiesTheSecretAndRemovingDropsIt() async throws {
        let (store, secrets) = store()
        store.save(SavedConnection(id: "a", name: "A", driver: "fake"), secrets: ["password": "pw"])
        let copy = try #require(await store.duplicate("a"))
        store.flushSecrets()
        #expect(store.saved.connections.map(\.name) == ["A", "A copy"])
        #expect(secrets.kept["\(copy.id).password"] == "pw")
        store.remove("a")
        store.flushSecrets()
        #expect(secrets.kept["a.password"] == nil)
        #expect(store.saved.connections.map(\.id) == [copy.id])
    }

    // MARK: Reading secrets

    /// A store with a connection `a`, whose password an earlier run saved.
    private func storeWithAPassword() -> (ConnectionStore, MemorySecrets) {
        let (store, secrets) = store()
        store.save(SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h"]))
        secrets.kept = ["a.password": "pw"]
        return (store, secrets)
    }

    private func waitForARead(_ secrets: MemorySecrets) async {
        await waitUntil { !secrets.reads.isEmpty }
    }

    @Test func aPasswordIsReadOnceHoweverOftenItConnects() async throws {
        let (store, secrets) = storeWithAPassword()
        async let first = store.open("a", database: nil)
        async let second = store.open("a", database: nil)
        #expect(try await [first.summary, second.summary] == ["h with pw", "h with pw"])
        store.connect("a")
        await settle(store, "a")
        #expect(store.state("a") == .connected(summary: "h with pw", databases: nil, current: nil))
        #expect(secrets.reads == ["a.password"])
        #expect(!secrets.wasUsedOnMain)
    }

    @Test func thatThereIsNoPasswordIsReadOnceToo() async throws {
        let (store, secrets) = store()
        store.save(SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h"]))
        for _ in 0..<2 { #expect(try await store.open("a", database: nil).summary == "h with no password") }
        #expect(secrets.reads == ["a.password"])
    }

    @Test func aChangedPasswordIsUsedWithoutReadingItAgain() async throws {
        let (store, secrets) = storeWithAPassword()
        let connection = try #require(store.saved.connection("a"))
        _ = try await store.settings(for: "a")
        let revision = store.secretRevision("a")
        store.save(connection, secrets: ["password": "pw"])
        #expect(store.secretRevision("a") == revision)
        store.save(connection, secrets: ["password": "new"])
        #expect(store.secretRevision("a") != revision)
        #expect(try await store.settings(for: "a")?["password"] == "new")
        store.save(connection, secrets: ["password": ""])
        #expect(try await store.settings(for: "a")?["password"] == nil)
        #expect(secrets.reads == ["a.password"])
        store.flushSecrets()
        #expect(secrets.kept.isEmpty && !secrets.wasUsedOnMain)
    }

    @Test func aRemovedConnectionLeavesNoPasswordBehind() async throws {
        let (store, _) = storeWithAPassword()
        let connection = try #require(store.saved.connection("a"))
        _ = try await store.settings(for: "a")
        store.remove("a")
        #expect(try await store.settings(for: "a") == nil)
        store.save(connection)
        #expect(try await store.settings(for: "a")?["password"] == nil)
    }

    /// Turned down, it does not connect without a password, and asks again.
    @Test func aRefusedReadIsNotRemembered() async throws {
        let (store, secrets) = storeWithAPassword()
        secrets.refuses = true
        store.connect("a")
        await settle(store, "a")
        guard case .failed(let why) = store.state("a") else { return #expect(Bool(false), "It connected.") }
        #expect(why.contains("Keychain"))
        secrets.refuses = false
        #expect(try await store.open("a", database: nil).summary == "h with pw")
        #expect(secrets.reads.count == 2)
    }

    /// The main thread is free while the prompt is up: a password typed then
    /// is the one used, whatever the prompt gives.
    @Test func aPasswordSavedWhileThePromptIsUpWins() async throws {
        let (store, secrets) = storeWithAPassword()
        let connection = try #require(store.saved.connection("a"))
        let release = DispatchSemaphore(value: 0)
        let isHeld = DispatchSemaphore(value: 0)
        // Held on a thread of its own: a lock is let go where it was taken.
        Thread.detachNewThread {
            secrets.prompt.withLock {
                isHeld.signal()
                release.wait()
            }
        }
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                isHeld.wait()
                done.resume()
            }
        }
        let opening = Task { try await store.open("a", database: nil).summary }
        await waitForARead(secrets)
        #expect(secrets.reads == ["a.password"])
        store.save(connection, secrets: ["password": "typed"])
        store.flushSecrets()
        #expect(secrets.kept == ["a.password": "typed"])
        release.signal()
        #expect(try await opening.value == "h with typed")
        #expect(secrets.reads == ["a.password"])
    }

    @Test func theSheetFillsInTheSecretsOnceTheyAreRead() async {
        let (store, secrets) = storeWithAPassword()
        func sheet() -> ConnectionSheetModel {
            let model = ConnectionSheetModel(registry: store.registry, editing: store.saved.connection("a"), taken: [])
            model.fillSecrets { try await store.storedSecrets("a") }
            return model
        }
        secrets.refuses = true
        let refused = sheet()
        await waitUntil { refused.outcome != nil }
        guard case .failure? = refused.outcome else { return #expect(Bool(false), "It does not say so.") }
        #expect(refused.values["password"] == nil && refused.result.1.isEmpty)

        secrets.refuses = false
        let typed = sheet()
        typed.values["password"] = "typed"
        typed.touchedSecrets = ["password"]
        let tested = sheet()
        // The test waits for the password.
        tested.runTest()
        await waitUntil { tested.outcome != nil }
        #expect(tested.outcome == .success("h with pw"))
        #expect(tested.values["password"] == "pw" && tested.result.1.isEmpty)
        #expect(typed.values["password"] == "typed")
    }

    @Test func connectingShowsTheCatalogOrTheError() async {
        let (store, _) = store()
        store.save(SavedConnection(id: "good", name: "Good", driver: "fake", values: ["host": "h"]), secrets: ["password": "pw"])
        store.save(SavedConnection(id: "bad", name: "Bad", driver: "fake", values: ["host": "bad"]))
        store.connect("good")
        store.connect("bad")
        await settle(store, "good")
        await settle(store, "bad")
        #expect(store.state("good") == .connected(summary: "h with pw", databases: nil, current: nil))
        #expect(tables(store, "good", nil) == ["t_"])
        #expect(store.state("bad") == .failed("no such host"))
        store.disconnect("good")
        #expect(store.state("good") == .disconnected)
    }

    /// Given up on while it connects: when it gets there, it is not shown.
    @Test func aConnectGivenUpOnStaysDisconnected() async throws {
        let (store, _) = store(FakeDriver(delay: .milliseconds(50)))
        store.save(SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h"]))
        store.connect("a")
        #expect(store.state("a") == .connecting)
        store.disconnect("a")
        try await Task.sleep(for: .milliseconds(150))
        #expect(store.state("a") == .disconnected)
    }

    /// A server of databases: they are listed, and none is read until asked,
    /// not even the one connected to; each is read on its own connection.
    @Test func eachDatabaseHasItsOwnCatalog() async {
        let (store, _) = store(FakeDriver(hasDatabases: true))
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        store.connect("s")
        await settle(store, "s", database: "app")
        #expect(store.state("s") == .connected(summary: "h with no password", databases: ["app", "postgres", "scratch"], current: "app"))
        #expect(store.catalog("s", database: "app") == nil)
        #expect(store.catalog("s", database: "scratch") == nil)
        store.loadCatalog("s", database: "app")
        await settle(store, "s", database: "app")
        #expect(tables(store, "s", "app") == ["t_app"])
        store.loadCatalog("s", database: "scratch")
        await settle(store, "s", database: "scratch")
        #expect(tables(store, "s", "scratch") == ["t_scratch"])
        store.disconnect("s")
        #expect(store.catalog("s", database: "app") == nil)
    }

    /// A database turned on and off from the panel: read and shown, then
    /// forgotten and folded, while the server stays connected.
    @Test func aDatabaseTurnsOnAndOff() async {
        let (store, _) = store(FakeDriver(hasDatabases: true))
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        let model = ConnectionsPanelModel(store: store)
        model.connect("s")
        await settle(store, "s", database: "app")
        model.openDatabase("s", "scratch")
        #expect(model.expanded.contains("s/scratch"))
        await settle(store, "s", database: "scratch")
        #expect(tables(store, "s", "scratch") == ["t_scratch"])
        model.expanded.insert("s/scratch/public")
        model.closeDatabase("s", "scratch")
        #expect(store.catalog("s", database: "scratch") == nil)
        #expect(!model.expanded.contains("s/scratch") && !model.expanded.contains("s/scratch/public"))
        guard case .connected = store.state("s") else {
            Issue.record("the server went with it: \(store.state("s"))")
            return
        }
        // Closed while it was being read: it stays closed.
        model.openDatabase("s", "postgres")
        model.closeDatabase("s", "postgres")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(store.catalog("s", database: "postgres") == nil)
    }

    /// A query run on a connection that was off turns it on and opens the
    /// tab's database and the schemas the query named; aliases and table
    /// names written before a dot are not schemas. Naming none opens the
    /// current schema. Nothing below a schema opens or closes, and the
    /// selection stays.
    @Test func aQueryRunOpensTheTreeToItsSchemas() async {
        let (store, _) = store(FakeDriver(hasDatabases: true))
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        let model = ConnectionsPanelModel(store: store)
        model.selected = "s"
        let moves = model.keyMoves
        model.reveal("s", database: "scratch", named: ["c", "sales"], current: "public")
        #expect(model.expanded.contains("s/scratch"))
        await until { model.expanded.contains("s/scratch/sales") }
        #expect(model.expanded == ["s/scratch", "s/scratch/sales"])
        // A folder the user opened stays open.
        model.expanded.insert("s/scratch/sales/Tables")
        model.reveal("s", database: "scratch", named: ["sales"], current: "public")
        #expect(model.expanded == ["s/scratch", "s/scratch/sales", "s/scratch/sales/Tables"])
        #expect(model.selected == "s" && model.keyMoves == moves)
        model.reveal("s", database: "app", named: ["c"], current: "public")
        await until { model.expanded.contains("s/app/public") }
        #expect(!model.expanded.contains("s/app/c"))
        // Done once: a later read of the same database opens nothing again.
        model.expanded.remove("s/app/public")
        store.refresh("s")
        await settle(store, "s", database: "app")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!model.expanded.contains("s/app/public"))
        model.reveal("gone", database: "x", named: ["y"], current: nil)
        #expect(!model.expanded.contains("gone/x"))
    }

    /// Without schemas a query run opens the database and leaves its folders
    /// alone, whatever it wrote before a dot. Its names are read all the same.
    @Test func aQueryRunOpensOnlyTheDatabaseWithoutSchemas() async {
        let (store, _) = store(FakeDriver(hasDatabases: true, hasSchemas: false))
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        let model = ConnectionsPanelModel(store: store)
        model.reveal("s", database: "app", named: ["sales"], current: nil)
        await until { tables(store, "s", "app") == ["t_app"] }
        #expect(model.expanded == ["s/app"])
        model.expanded.insert("s/app/Tables")
        model.reveal("s", database: "app", named: [], current: nil)
        #expect(model.expanded == ["s/app", "s/app/Tables"])
        #expect(model.selected == nil)
    }

    private func until(_ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    /// The panel reads what it shows and lets every connection go.
    @Test func thePanelHoldsNoConnection() async {
        let driver = FakeDriver(hasDatabases: true)
        let (store, _) = store(driver)
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        store.connect("s")
        await settle(store, "s", database: "app")
        store.loadCatalog("s", database: "scratch")
        await settle(store, "s", database: "scratch")
        #expect(tables(store, "s", "scratch") == ["t_scratch"])
        try? await Task.sleep(for: .milliseconds(20))
        #expect(driver.ledger.open == 0)
    }

    private func runAndWait(_ pane: QueryPane) async {
        pane.run()
        await waitUntil { !pane.isBusy }
    }

    private func waitFor(_ condition: () -> Bool) async {
        await waitUntil(condition)
    }

    /// Reads no names, which takes a second connection for a moment: only
    /// the tab's own is counted.
    private var withoutNames: Appearance {
        var appearance = Appearance()
        appearance.databaseCompletes = false
        return appearance
    }

    /// A tab's connection lights the panel while it is open, and closes
    /// once it has sat unused.
    @Test func anUnusedTabLetsItsConnectionGo() async {
        let driver = FakeDriver(hasDatabases: true)
        let (store, _) = store(driver)
        store.idleTimeout = nil
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        let pane = QueryPane(settings: ["connection": "s", "text": "select 1"], appearance: withoutNames, connections: store)
        await runAndWait(pane)
        #expect(driver.ledger.open == 1)
        #expect(store.isLive("s") && store.isLive("s", database: "app") && !store.isLive("s", database: "scratch"))
        store.idleTimeout = .milliseconds(50)
        await runAndWait(pane)
        await waitFor { driver.ledger.open == 0 }
        #expect(driver.ledger.open == 0)
        #expect(!store.isLive("s"))
        // The next run connects again.
        store.idleTimeout = nil
        await runAndWait(pane)
        #expect(driver.ledger.open == 1)
        pane.terminate()
    }

    /// Closing would lose a transaction, `SET` values or temporary tables:
    /// it stays open until that is over.
    @Test func aTabWithSomethingToLoseStaysOpen() async {
        let driver = FakeDriver(hasDatabases: true)
        let (store, _) = store(driver)
        store.idleTimeout = .milliseconds(50)
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        let pane = QueryPane(settings: ["connection": "s", "text": "begin"], appearance: withoutNames, connections: store)
        driver.ledger.reason = "in a transaction"
        await runAndWait(pane)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(driver.ledger.open == 1)
        driver.ledger.reason = nil
        await waitFor { driver.ledger.open == 0 }
        #expect(driver.ledger.open == 0)
    }

    /// Turned off in the panel: the tabs on it let go, the one on another
    /// database only when its own is turned off.
    @Test func turningOffInThePanelClosesTheTabsOnIt() async {
        let driver = FakeDriver(hasDatabases: true)
        let (store, _) = store(driver)
        store.idleTimeout = nil
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        let onApp = QueryPane(settings: ["connection": "s", "text": "select 1"], appearance: Appearance(), connections: store)
        let onScratch = QueryPane(
            settings: ["connection": "s", "database": "scratch", "text": "select 1"], appearance: Appearance(), connections: store)
        await runAndWait(onApp)
        await runAndWait(onScratch)
        // The one that reads the names closes by itself.
        await waitFor { driver.ledger.open == 2 }
        #expect(driver.ledger.open == 2)
        store.closeDatabase("s", "app")
        await waitFor { driver.ledger.open == 1 }
        #expect(store.isLive("s", database: "scratch") && !store.isLive("s", database: "app"))
        store.disconnect("s")
        await waitFor { driver.ledger.open == 0 }
        #expect(driver.ledger.open == 0 && !store.isLive("s"))
    }

    /// No database named, and the default one is not there: browse from the
    /// one every server has.
    @Test func noDatabaseNamedFallsBackToTheServersOwn() async {
        let (store, _) = store(FakeDriver(hasDatabases: true))
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h"]))
        store.connect("s")
        await settle(store, "s", database: "postgres")
        guard case .connected(_, _, let current) = store.state("s") else {
            Issue.record("not connected: \(store.state("s"))")
            return
        }
        #expect(current == "postgres")
    }

    @Test func aQueryTabOnAnotherDatabaseSavesItAndSaysIt() {
        let (store, _) = store(FakeDriver(hasDatabases: true))
        store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["host": "h"]))
        let pane = QueryPane(settings: ["connection": "s", "database": "scratch"], appearance: Appearance(), connections: store)
        #expect(pane.title == "Local · scratch")
        #expect(pane.savedSettings == ["driver": "fake", "connection": "s", "database": "scratch", "text": ""])
    }

    @Test func aQueryTabOnASavedConnectionSavesItsIdAndItsName() {
        let (store, _) = store()
        store.save(SavedConnection(id: "a", name: "Prod", driver: "fake", values: ["host": "h"]), secrets: ["password": "pw"])
        let pane = QueryPane(settings: ["connection": "a", "text": "select 1"], appearance: Appearance(), connections: store)
        #expect(pane.title == "Prod")
        #expect(pane.savedSettings == ["driver": "fake", "connection": "a", "text": "select 1"])
    }

    @Test func theSheetKeepsSecretsApartAndOnlyThoseTyped() {
        let (store, _) = store()
        let model = ConnectionSheetModel(
            registry: store.registry,
            editing: SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h", "url": "left over"]),
            secrets: ["password": "old"], taken: [])
        #expect(model.values["password"] == "old")
        #expect(model.result.1.isEmpty)
        model.binding(ConnectionField(id: "password", label: "", kind: .secret)).wrappedValue = "new"
        let (connection, secrets) = model.result
        #expect(connection.values == ["host": "h"])
        #expect(secrets == ["password": "new"])
    }

    @Test func theSheetHasThePagesItsDriverHasFieldsFor() {
        let (store, _) = store()
        let model = ConnectionSheetModel(registry: store.registry, editing: nil, taken: [])
        #expect(model.driverID == "fake" && model.pages == [.details])
        model.driverID = "postgres"
        #expect(model.pages == [.details, .ssh, .ssl])
        #expect(model.fields(on: .ssl).map(\.id) == ["sslmode", "sslrootcert", "sslcert", "sslkey"])
    }

    /// Dimmed, not gone, until a mode uses them; each mode says what it does.
    @Test func theSSLFieldsFollowTheMode() throws {
        for (driver, mode, plain, encrypted) in [
            ("postgres", "sslmode", ["", "disable"], ["require", "verify-ca", "verify-full"]),
            ("mysql", "ssl-mode", ["", "disabled"], ["required", "verify_identity"]),
        ] {
            let model = ConnectionSheetModel(
                registry: Drivers.registry, editing: SavedConnection(id: "p", name: "P", driver: driver), taken: [])
            let fields = model.fields(on: .ssl)
            let picker = try #require(fields.first)
            guard case .choice(let choices) = picker.kind else { Issue.record("not a choice"); return }
            #expect(picker.id == mode && choices.map(\.value) == plain + encrypted)
            for choice in choices {
                model.values[mode] = choice.value
                #expect(model.note(picker) == choice.note && choice.note != nil)
                #expect(model.fields(on: .ssl) == fields)
                for field in fields.dropFirst() { #expect(model.applies(field) == encrypted.contains(choice.value)) }
            }
        }
    }

    /// What goes with one way to authenticate shows only for that one.
    @Test func theSSHPageFollowsTheAuthentication() {
        let (store, _) = store()
        let model = ConnectionSheetModel(
            registry: store.registry, editing: SavedConnection(id: "p", name: "P", driver: "postgres"), taken: [])
        let always = ["ssh-host", "ssh-port", "ssh-user", "ssh-auth"]
        #expect(model.fields(on: .ssh).map(\.id) == always)
        model.values["ssh-auth"] = "key"
        #expect(model.fields(on: .ssh).map(\.id) == always + ["ssh-key", "ssh-passphrase"])
        model.values["ssh-auth"] = "password"
        #expect(model.fields(on: .ssh).map(\.id) == always + ["ssh-password"])
    }

    @Test func aBlankConnectionIsNotSavedAndSaysWhy() async {
        for driver in Drivers.registry.drivers {
            let model = ConnectionSheetModel(registry: Drivers.registry, editing: nil, taken: [])
            model.driverID = driver.id
            var saves = 0
            model.onSave = { _, _ in saves += 1 }
            #expect(!model.showsProblems)
            model.name = "  "
            model.save()
            #expect(saves == 0 && model.showsProblems && model.fieldToFocus == ConnectionSheetModel.nameField)
            model.name = "Prod"
            model.save()
            #expect(saves == 0 && model.fieldToFocus == "host")
            model.runTest()
            #expect(!model.isTesting)
            model.values["host"] = "db"
            model.save()
            await waitUntil { saves == 1 && !model.isSaving }
        }
    }

    /// The dialog stays, with what was typed, and nothing is saved.
    @Test func aPasswordTheKeychainRefusesIsSaid() async throws {
        let (store, secrets) = store()
        let model = ConnectionSheetModel(registry: store.registry, editing: nil, taken: [])
        var closes = 0
        model.onSave = {
            try await store.saveOnceSecretsAreKept($0, secrets: $1)
            closes += 1
        }
        model.values["host"] = "db"
        model.binding(ConnectionField(id: "password", label: "", kind: .secret)).wrappedValue = "pw"
        secrets.refuses = true
        model.save()
        #expect(model.progress != nil)
        await waitUntil { !model.isSaving }
        guard case .failure? = model.outcome else { Issue.record("It does not say so."); return }
        #expect(closes == 0 && store.saved.connections.isEmpty && model.values["password"] == "pw")
        secrets.refuses = false
        model.save()
        await waitUntil { closes == 1 }
        #expect(store.saved.connections.map(\.name) == ["db"])
        #expect(secrets.kept == ["\(model.id).password": "pw"] && !secrets.wasUsedOnMain)
    }

    @Test func aNewConnectionIsNamedAfterItsHostUntilOneIsTyped() {
        let taken = [SavedConnection(id: "a", name: "db", driver: "fake")]
        let (store, _) = store()
        let model = ConnectionSheetModel(registry: store.registry, editing: nil, taken: taken)
        #expect(model.name.isEmpty && model.firstField == "host")
        model.values["host"] = "d"
        #expect(model.name == "d")
        model.values["host"] = "db"
        #expect(model.name == "db 2")
        model.name = "Prod"
        model.values["host"] = "other"
        #expect(model.name == "Prod")
        model.name = ""
        #expect(model.nameProblem != nil)
        model.values["host"] = "else"
        #expect(model.name == "else")

        let edited = ConnectionSheetModel(registry: store.registry, editing: taken[0], taken: taken)
        edited.values["host"] = "other"
        #expect(edited.name == "db" && edited.firstField == ConnectionSheetModel.nameField)
    }

    @Test func onlyANewConnectionAsksForItsDatabase() {
        let model = ConnectionSheetModel(registry: Drivers.registry, editing: nil, taken: [])
        #expect(model.isChoosingDriver)
        model.choose(driver: "mysql")
        #expect(!model.isChoosingDriver && model.driverID == "mysql")
        let editing = SavedConnection(id: "p", name: "P", driver: "postgres")
        #expect(!ConnectionSheetModel(registry: Drivers.registry, editing: editing, taken: []).isChoosingDriver)
        #expect(!ConnectionSheetModel(registry: DriverRegistry([FakeDriver()]), editing: nil, taken: []).isChoosingDriver)
    }

    /// A test that hangs must not take what was typed with it.
    @Test func cancelStopsATestFirstAndThenCloses() async {
        let (store, _) = store(FakeDriver(delay: .seconds(60)))
        let model = ConnectionSheetModel(registry: store.registry, editing: nil, taken: [])
        var closes = 0
        model.onCancel = { closes += 1 }
        model.values["host"] = "db"
        model.runTest()
        #expect(model.isTesting && model.progress != nil)
        model.cancel()
        #expect(!model.isTesting && model.outcome == nil && closes == 0)
        model.cancel()
        #expect(closes == 1)
    }

    @Test func theSidebarSaysWhichPagesAreOnOrHaveAProblem() {
        let model = ConnectionSheetModel(
            registry: Drivers.registry, editing: SavedConnection(id: "p", name: "P", driver: "postgres"), taken: [])
        model.isOn(.ssh).wrappedValue = true
        #expect(model.badge(.details) == nil && model.badge(.ssh) == .on && model.badge(.ssl) == nil)
        model.save()
        #expect(model.badge(.details) == .problem && model.badge(.ssh) == .problem && model.badge(.ssl) == nil)
        model.values["ssh-host"] = "jump"
        #expect(model.badge(.ssh) == .on)
    }

    /// The first problem is turned to, whatever page it is on; a page that is
    /// off has none.
    @Test func savingTurnsToThePageWithTheProblem() async throws {
        let model = ConnectionSheetModel(
            registry: Drivers.registry,
            editing: SavedConnection(id: "p", name: "P", driver: "postgres", values: ["host": "db"]), taken: [])
        var saves = 0
        model.onSave = { _, _ in saves += 1 }
        model.values["sslrootcert"] = "/nonexistent/ca.crt"
        model.save()
        await waitUntil { saves == 1 && !model.isSaving }
        model.values["sslmode"] = "require"
        model.save()
        #expect(saves == 1 && model.page == .ssl && model.fieldToFocus == "sslrootcert")
        model.isOn(.ssh).wrappedValue = true
        model.save()
        #expect(saves == 1 && model.page == .ssh && model.fieldToFocus == "ssh-host")
        model.values["port"] = "99999"
        model.save()
        #expect(saves == 1 && model.page == .details && model.fieldToFocus == "port")
    }

    /// A page turned off keeps what was typed, for when it is on again.
    @Test func thePagesAreSavedWithTheirSecretsInTheKeychain() async throws {
        let (store, secrets) = store()
        let model = ConnectionSheetModel(
            registry: store.registry, editing: SavedConnection(id: "p", name: "P", driver: "postgres"), taken: [])
        model.onSave = { try await store.saveOnceSecretsAreKept($0, secrets: $1) }
        model.values["host"] = " db "
        model.isOn(.ssh).wrappedValue = true
        model.values["ssh-host"] = "jump"
        model.values["ssh-auth"] = "password"
        let password = try #require(model.fields(on: .ssh).last)
        model.binding(password).wrappedValue = "pw"
        model.values["sslrootcert"] = "~/ca.crt"
        model.save()
        await waitUntil { store.saved.connection("p") != nil }
        #expect(store.saved.connection("p")?.values == [
            "host": "db", "use-ssh": "true", "ssh-host": "jump", "ssh-auth": "password", "sslrootcert": "~/ca.crt",
        ])
        store.flushSecrets()
        #expect(secrets.kept == ["p.ssh-password": "pw"])
        #expect(try await store.settings(for: "p")?["ssh-password"] == "pw")
        store.remove("p")
        store.flushSecrets()
        #expect(secrets.kept.isEmpty)
    }
}

@MainActor @Suite struct CatalogFolderTests {
    private func model(_ driver: any DatabaseDriver) -> ConnectionsPanelModel {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: MemorySecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: driver.id, values: [:]))
        return ConnectionsPanelModel(store: store)
    }

    /// Everything a driver lists is in one folder, and in one only.
    @Test func everyKindHasOneFolder() {
        let kinds: [CatalogObject.Kind] = [.table, .foreignTable, .view, .materializedView, .function, .procedure]
        let nodes = kinds.map { CatalogNode(name: $0.rawValue, kind: $0.rawValue) }
        #expect(CatalogFolder.tables.contents(of: nodes) == Array(nodes[0...1]))
        #expect(CatalogFolder.views.contents(of: nodes) == Array(nodes[2...3]))
        #expect(CatalogFolder.functions.contents(of: nodes) == Array(nodes[4...5]))
    }

    @Test func aFolderHasTheIconOfItsRows() {
        #expect(CatalogFolder.allCases.map(\.style.icon) == [.table, .pictureInPicture, .function])
    }

    /// Rows are told apart by path, so no two in a folder may share one.
    @Test func overloadsAreRowsOfTheirOwn() {
        let nodes = [
            CatalogNode(name: "add", kind: "function", signature: "a integer"),
            CatalogNode(name: "add", kind: "function", signature: ""),
            CatalogNode(name: "add", kind: "procedure", signature: ""),
        ]
        #expect(Set(nodes.map(\.rowName)).count == 3)
        #expect(CatalogNode(name: "orders", kind: "table").rowName == "orders")
    }

    @Test func emptyFoldersShow() {
        #expect(model(PostgresDriver()).folders([], schema: "public", on: "s") == [.tables, .views, .functions])
        #expect(model(MySQLDriver()).folders([], schema: nil, on: "s") == [.tables, .views, .functions])
        // The server's own functions are not read, so none are claimed.
        #expect(model(PostgresDriver()).folders([], schema: "pg_catalog", on: "s") == [.tables, .views])
    }

    @Test func createOffersWhatTheDriverCanMake() {
        let postgres = model(PostgresDriver()), mysql = model(MySQLDriver())
        #expect(postgres.creatable(in: .tables, database: "app", schema: "public", on: "s") == [.table])
        #expect(postgres.creatable(in: .tables, database: "app", schema: "pg_catalog", on: "s").isEmpty)
        #expect(postgres.creatable(in: .views, database: "app", schema: "public", on: "s") == [.view, .materializedView])
        #expect(postgres.creatable(in: .functions, database: "app", schema: "public", on: "s") == [.function, .procedure])
        #expect(postgres.creatable(in: .views, database: "app", schema: "pg_catalog", on: "s").isEmpty)
        #expect(mysql.creatable(in: .tables, database: "app", schema: nil, on: "s") == [.table])
        #expect(mysql.creatable(in: .tables, database: "mysql", schema: nil, on: "s").isEmpty)
        let orders = CatalogObject(kind: .table, name: "orders")
        #expect(mysql.canDesign(orders, database: "app", on: "s") && !mysql.canDesign(orders, database: "sys", on: "s"))
        #expect(!postgres.canDesign(CatalogObject(kind: .foreignTable, schema: "public", name: "far"), database: "app", on: "s"))
        #expect(mysql.creatable(in: .views, database: "app", schema: nil, on: "s") == [.view])
        #expect(mysql.creatable(in: .functions, database: "app", schema: nil, on: "s") == [.function, .procedure])
    }
}

@Suite struct CatalogIconTests {
    /// A busy lamp breathes between full and a third, never out.
    @Test func aBusyLampPulsesBetweenFullAndAThird() {
        let samples = stride(from: 0.0, to: 1.2, by: 0.01).map { Pulse.opacity(at: $0) }
        #expect(abs(samples[0] - 1) < 0.001)
        #expect(abs(Pulse.opacity(at: 0.6) - 1.0 / 3) < 0.001)
        #expect(samples.allSatisfy { $0 >= 1.0 / 3 - 0.001 && $0 <= 1.001 })
        #expect(abs(Pulse.opacity(at: 1.2) - Pulse.opacity(at: 0)) < 0.001)
    }

    @Test func aColumnsIconFollowsWhatItHolds() {
        let kinds: [(String, CatalogIcon.ValueKind)] = [
            ("bigint", .number), ("int4", .number), ("integer", .number), ("numeric(10,2)", .number),
            ("double precision", .number), ("character varying(40)", .text), ("text", .text), ("citext", .text),
            ("nvarchar", .text), ("timestamp with time zone", .time), ("date", .time), ("interval", .time),
            ("boolean", .boolean), ("jsonb", .document), ("uuid", .identifier), ("bytea", .binary),
            ("longblob", .binary), ("text[]", .list), ("integer[]", .list), ("point", .other), ("tsvector", .other),
        ]
        for (type, kind) in kinds {
            #expect(CatalogIcon.valueKind(type) == kind, "\(type)")
        }
    }
}

/// The driver has waited long enough: another database on the same server is not waited for as well.
@MainActor
@Test func aServerThatWasWaitedForIsNotTriedAgain() async {
    let driver = FakeDriver(hasDatabases: true)
    let error = await #expect(throws: DatabaseError.self) {
        try await ConnectionStore.connectToBrowse(driver, ConnectionSettings(["host": "silent"]))
    }
    #expect(error?.message == "no answer" && driver.ledger.tries == 1)
}

/// Everything that connects goes by the SSH page: with the page on and no SSH
/// host, nothing goes straight to the database instead.
@MainActor
@Test func connectionsGoThroughTheTunnelAskedFor() async {
    for driver in Drivers.registry.drivers {
        let settings = ConnectionSettings(["host": "127.0.0.1", "port": "1", "use-ssh": "true"])
        let tested = await #expect(throws: DatabaseError.self) { try await ConnectionStore.test(driver, settings) }
        #expect(tested?.message == "SSH tunnel: Host is required.")
        let browsed = await #expect(throws: DatabaseError.self) {
            try await ConnectionStore.connectToBrowse(driver, settings)
        }
        #expect(browsed?.message == "SSH tunnel: Host is required.")
    }
}
