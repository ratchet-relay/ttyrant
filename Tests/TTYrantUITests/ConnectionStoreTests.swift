import DatabaseDriver
import Foundation
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class MemorySecrets: SecretStore {
    var kept: [String: String] = [:]
    func secret(_ account: String) -> String? { kept[account] }
    func setSecret(_ value: String?, for account: String) {
        kept[account] = value.flatMap { $0.isEmpty ? nil : $0 }
    }
}

private struct FakeConnection: DatabaseConnection {
    let summary: String
    let database: String?
    var databases = ["app", "postgres", "scratch"]
    func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] { [] }
    func cancel() {}
    func databases() async throws -> [String] { databases }
    /// A table named after the database it is in.
    func catalog() async throws -> [CatalogNode] {
        [CatalogNode(name: "public", kind: "schema", children: [CatalogNode(name: "t_\(database ?? "")", kind: "table")])]
    }
    func close() async {}
}

/// Connects to anything but host `bad`, after `delay`. With `hasDatabases`
/// it is a server of databases, which has no database for a blank one.
private struct FakeDriver: DatabaseDriver {
    var delay: Duration = .zero
    var hasDatabases = false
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
        if settings["host"] == "bad" { throw DatabaseError(kind: .connection, message: "no such host") }
        if hasDatabases, settings["db"] == nil { throw DatabaseError(kind: .connection, message: "database \"me\" does not exist") }
        return FakeConnection(
            summary: "\(settings["host"] ?? "?") with \(settings["password"] ?? "no password")",
            database: hasDatabases ? settings["db"] : nil)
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

    @Test func aPasswordGoesToTheSecretStoreAndNotTheFile() {
        let (store, secrets) = store()
        let connection = SavedConnection(id: "a", name: "A", driver: "fake", values: ["host": "h", "password": "pw"])
        store.save(connection, secrets: ["password": "pw"])
        #expect(store.saved.connection("a")?.values == ["host": "h"])
        #expect(!String(decoding: store.saved.encoded(), as: UTF8.self).contains("pw"))
        #expect(secrets.kept == ["a.password": "pw"])
        #expect(store.settings(for: "a")?.values == ["host": "h", "password": "pw"])
    }

    /// Editing without typing a password keeps the one there was.
    @Test func aSecretLeftAloneIsKept() {
        let (store, secrets) = store()
        store.save(SavedConnection(id: "a", name: "A", driver: "fake"), secrets: ["password": "pw"])
        store.save(SavedConnection(id: "a", name: "Renamed", driver: "fake"))
        #expect(secrets.kept["a.password"] == "pw")
        store.save(SavedConnection(id: "a", name: "Renamed", driver: "fake"), secrets: ["password": ""])
        #expect(secrets.kept["a.password"] == nil)
    }

    @Test func aPasswordInsideAURLIsNotWritten() {
        let (store, _) = store()
        store.save(SavedConnection(id: "p", name: "P", driver: "postgres", values: ["url": "postgresql://me:secret@db/app"]))
        #expect(store.saved.connection("p")?.values["url"] == "postgresql://me@db/app")
    }

    @Test func duplicatingCopiesTheSecretAndRemovingDropsIt() throws {
        let (store, secrets) = store()
        store.save(SavedConnection(id: "a", name: "A", driver: "fake"), secrets: ["password": "pw"])
        let copy = try #require(store.duplicate("a"))
        #expect(store.saved.connections.map(\.name) == ["A", "A copy"])
        #expect(secrets.kept["\(copy.id).password"] == "pw")
        store.remove("a")
        #expect(secrets.kept["a.password"] == nil)
        #expect(store.saved.connections.map(\.id) == [copy.id])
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

    /// A server of databases: they are listed, the one connected to is read
    /// at once, another on its own connection when asked.
    @Test func eachDatabaseHasItsOwnCatalog() async {
        let (store, _) = store(FakeDriver(hasDatabases: true))
        store.save(SavedConnection(id: "s", name: "S", driver: "fake", values: ["host": "h", "db": "app"]))
        store.connect("s")
        await settle(store, "s", database: "app")
        #expect(store.state("s") == .connected(summary: "h with no password", databases: ["app", "postgres", "scratch"], current: "app"))
        #expect(tables(store, "s", "app") == ["t_app"])
        #expect(store.catalog("s", database: "scratch") == nil)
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
}

@Suite struct CatalogIconTests {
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
