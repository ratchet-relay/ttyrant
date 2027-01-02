import DatabaseDriver
import Foundation
import Observation
import os
import Security
import TTYrantKit

/// A query tab on a saved connection, as the store sees it.
@MainActor
protocol SavedConnectionUser: AnyObject {
    var savedConnectionID: String? { get }
    /// The database its connection is on, while it has one.
    var connectedDatabase: String? { get }
    /// Closes its connection; the next run connects again. What is returned
    /// ends once it is closed; nil when it had none.
    @discardableResult
    func letGoOfConnection() -> Task<Void, Never>?
    /// Stops the advice on a plan that was made there, which has a connection
    /// of its own and goes on when the tab moves. A nil database is any. What
    /// is returned ends once that is closed; nil when there is none.
    @discardableResult
    func stopAdvice(on connection: String, database: String?) -> Task<Void, Never>?
}

/// Where secrets are kept, by account name. The app uses the Keychain;
/// tests use a dictionary. Called off the main thread.
protocol SecretStore: AnyObject, Sendable {
    /// Nil when there is none; throws when there may be one that could not
    /// be read, as when the user turns down macOS's prompt.
    func secret(_ account: String) throws -> String?
    /// Nil or empty removes it. Throws when it could not be written.
    func setSecret(_ value: String?, for account: String) throws
}

/// Generic passwords in the login Keychain, under one service.
final class KeychainSecrets: SecretStore {
    struct ReadError: Error {
        let status: OSStatus
    }

    struct WriteError: Error {
        let status: OSStatus
    }

    /// macOS lets only the build that made an entry read it without asking,
    /// so a development build must not make the installed app's.
    static let standardService =
        ShellIntegration.isInstalledApp ? "TTYrant database connection" : "TTYrant database connection (development)"
    static let pluginService = ShellIntegration.isInstalledApp ? "TTYrant plugin" : "TTYrant plugin (development)"
    /// The service of that name as this build has it: a development build's has a twin of its own.
    static func service(named name: String) -> String { ShellIntegration.isInstalledApp ? name : "\(name) (development)" }

    private let service: String

    init(service: String = standardService) {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func secret(_ account: String) throws -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ReadError(status: status) }
        return (found as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    func setSecret(_ value: String?, for account: String) throws {
        let status = replace(value, for: account)
        if status != errSecSuccess {
            Logger(subsystem: "com.ttyrant.TTYrant", category: "connections")
                .error("A password was not saved in the Keychain: \(status)")
            throw WriteError(status: status)
        }
    }

    /// Replaces the entry: one that is updated keeps its access list, and
    /// with it the prompt when another build made it.
    func replace(_ value: String?, for account: String) -> OSStatus {
        let query = query(account)
        let removed = SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty else { return removed == errSecItemNotFound ? errSecSuccess : removed }
        let data = Data(value.utf8)
        var added = query
        added[kSecValueData as String] = data
        var status = SecItemAdd(added as CFDictionary, nil)
        // It could not be deleted.
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        return status
    }
}

/// The saved connections, kept in step with their file, and the ones the
/// Connections panel has open to browse. One for the app: every window's
/// panel shows the same.
@MainActor
@Observable
final class ConnectionStore {
    static let fileURL = ShellIntegration.configFolder.appendingPathComponent("connections.json")

    enum State: Equatable {
        case disconnected
        case connecting
        /// `databases` is nil for a driver whose servers hold one database;
        /// `current` is the one the connection is on.
        case connected(summary: String, databases: [String]?, current: String?)
        case failed(String)
    }

    /// What one database holds, as far as it is known.
    enum Catalog: Equatable {
        case loading
        case loaded([CatalogNode])
        case failed(String)
        /// The driver has none to read, and why. Nothing went wrong.
        case unavailable(String)
    }

    /// The catalog key for a driver without databases.
    static let onlyDatabase = ""

    private(set) var saved = SavedConnections()
    /// By connection id; missing means disconnected.
    private(set) var states: [String: State] = [:]
    /// By connection id, then database name (`onlyDatabase` for a driver
    /// without databases); missing means not asked for yet.
    private(set) var catalogs: [String: [String: Catalog]] = [:]

    /// Bumped by each change made to a database from here, and each time its
    /// catalog is read again, by connection id, then database in lower case:
    /// SQL may name one in another case than the server has it.
    private var revisions: [String: [String: Int]] = [:]

    @ObservationIgnored let registry: DriverRegistry
    /// The queries saved with each connection's databases.
    @ObservationIgnored let queries: SavedQueryStore
    @ObservationIgnored private let secrets: SecretCache
    /// Bumped when a connection's secrets change, by its id.
    @ObservationIgnored private var secretRevisions: [String: Int] = [:]
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var file: WatchedFile?
    /// Bumped by every connect and disconnect, so a connect that finishes
    /// after the user gave up on it is closed and not shown.
    @ObservationIgnored private var attempts: [String: Int] = [:]
    /// What `connect` is doing for each, to stop when that is not wanted any more.
    @ObservationIgnored private var connecting: [String: Task<Void, Never>] = [:]
    /// A reread under way. There is one at a time: on a slow server more of
    /// them only make each other slower.
    private struct Reread {
        /// Tells it from a later one, when it was given up on meanwhile.
        let number: Int
        let began = ContinuousClock.now
        /// Something may have changed since it began: another read follows.
        var isAskedAgain = false
        /// What the panel shows is newer than what it will find.
        var isOutdated = false
    }
    /// That of each catalog, by connection id, then database.
    private var rereads: [String: [String: Reread]] = [:]
    /// That of each connection's list of databases.
    private var listRereads: [String: Reread] = [:]
    @ObservationIgnored private var lastReread = 0
    /// How long a reread may take before the next one asked for replaces it. Its
    /// connection may be dead, which nothing tells until the system gives up on it.
    @ObservationIgnored var rereadPatience = Duration.seconds(120)

    /// Open query-tab connections, by saved connection id, then database
    /// (`onlyDatabase` for a driver without databases): what lights a
    /// connection or a database the panel has not turned on.
    private(set) var live: [String: [String: Int]] = [:]
    /// The tabs that run on saved connections, to tell them to let go.
    @ObservationIgnored private let users = NSHashTable<AnyObject>.weakObjects()
    /// How long a tab's connection may sit unused; nil keeps it.
    var idleTimeout: Duration? = .seconds(Appearance.defaultDatabaseIdleMinutes * 60)

    /// `fileURL` nil keeps everything in memory, for tests. The queries are
    /// in a folder beside that file.
    init(registry: DriverRegistry = Drivers.registry, secrets: SecretStore = KeychainSecrets(), fileURL: URL? = fileURL) {
        self.registry = registry
        self.secrets = SecretCache(secrets)
        self.fileURL = fileURL
        queries = SavedQueryStore(
            files: (fileURL?.deletingLastPathComponent().appendingPathComponent("queries", isDirectory: true))
                .map(SavedQueryFiles.init))
    }

    func start() {
        guard let fileURL, file == nil else { return }
        // Host and user names are no secrets, but no other account needs them.
        let file = WatchedFile(url: fileURL, format: .connections) { [weak self] data in
            self?.loaded(SavedConnections(json: data))
        }
        self.file = file
        file.start()
    }

    func state(_ id: String) -> State { states[id] ?? .disconnected }

    func driver(of connection: SavedConnection) -> (any DatabaseDriver)? {
        registry.driver(connection.driver)
    }

    /// The database a connection is on when nothing names another, as far as
    /// is known: the one saved with it, or the one the panel landed on.
    func ownDatabase(of id: String) -> String? {
        guard let connection = saved.connection(id), let driver = driver(of: connection) else { return nil }
        guard let field = driver.databaseField else { return Self.onlyDatabase }
        if let named = connection.values[field], !named.isEmpty { return named }
        if case .connected(_, _, let current) = state(id) { return current }
        return nil
    }

    // MARK: Editing

    /// Adds or replaces it. Its secret fields go to the Keychain, and only
    /// what the driver calls savable goes to the file. `secrets` holds the
    /// secret fields the user typed: a field left out keeps what was kept.
    func save(_ connection: SavedConnection, secrets typed: [String: String] = [:]) {
        for (field, value) in secretValues(typed, of: connection)
        where secrets.set(value, for: account(connection.id, field)) {
            secretRevisions[connection.id, default: 0] += 1
        }
        keep(connection, hasNewSecrets: !typed.isEmpty)
    }

    /// As `save`, but the secrets come first: when the Keychain does not take
    /// one, it throws and the connection is as it was.
    func saveOnceSecretsAreKept(_ connection: SavedConnection, secrets typed: [String: String]) async throws {
        let secretValues = secretValues(typed, of: connection)
        do {
            for (field, value) in secretValues where try await secrets.write(value, for: account(connection.id, field)) {
                secretRevisions[connection.id, default: 0] += 1
            }
        } catch {
            // One never saved would leave behind those that were taken.
            if saved.connection(connection.id) == nil {
                for (field, _) in secretValues { secrets.set(nil, for: account(connection.id, field)) }
            }
            throw DatabaseError(
                kind: .connection, message: "TTYrant could not save the password in the Keychain, so nothing was saved.",
                hint: "Check that your login keychain is unlocked, then try again.")
        }
        keep(connection, hasNewSecrets: !typed.isEmpty)
    }

    /// The typed values of the fields its driver calls secret, by field id.
    private func secretValues(_ typed: [String: String], of connection: SavedConnection) -> [(String, String)] {
        (driver(of: connection)?.connectionFields ?? []).filter { $0.kind == .secret }
            .compactMap { field in typed[field.id].map { (field.id, $0) } }
    }

    private func keep(_ connection: SavedConnection, hasNewSecrets: Bool) {
        var kept = connection
        if let driver = driver(of: connection) {
            kept.values = driver.savable(ConnectionSettings(connection.values)).values.filter { !$0.value.isEmpty }
        }
        let changed = saved.connection(connection.id).map { $0 != kept } ?? false
        saved.save(kept)
        write()
        // What it was open with is not what it is now.
        if changed || hasNewSecrets, states[connection.id] != nil { disconnect(connection.id) }
    }

    func remove(_ id: String) {
        guard let connection = saved.connection(id) else { return }
        disconnect(id)
        for field in driver(of: connection)?.connectionFields ?? [] where field.kind == .secret {
            secrets.set(nil, for: account(id, field.id))
        }
        saved.remove(id)
        write()
    }

    /// The copy goes without the secrets if they cannot be read.
    @discardableResult
    func duplicate(_ id: String) async -> SavedConnection? {
        let secrets = (try? await storedSecrets(id)) ?? [:]
        guard let original = saved.connection(id) else { return nil }
        let copy = original.duplicated(among: saved.connections)
        save(copy, secrets: secrets)
        return copy
    }

    /// The secret fields kept for it, by field id. Throws when macOS does
    /// not let the app read one.
    func storedSecrets(_ id: String) async throws -> [String: String] {
        guard let connection = saved.connection(id), let driver = driver(of: connection) else { return [:] }
        var found: [String: String] = [:]
        for field in driver.connectionFields where field.kind == .secret {
            do {
                found[field.id] = try await secrets.secret(account(id, field.id))
            } catch {
                throw DatabaseError(
                    kind: .connection, message: "TTYrant could not read this connection's password from the Keychain.",
                    hint: "Try again and allow it, or edit the connection and enter the password again.")
            }
        }
        return found
    }

    /// Everything a driver needs to connect: the saved fields and the
    /// secrets from the Keychain. Nil when the connection is gone.
    func settings(for id: String) async throws -> ConnectionSettings? {
        let secrets = try await storedSecrets(id)
        // Looked up after the wait, in which it may have been edited.
        guard let connection = saved.connection(id) else { return nil }
        return ConnectionSettings(connection.values.merging(secrets) { _, secret in secret })
    }

    /// Changes when a secret of the connection does, so that can be told
    /// without reading one.
    func secretRevision(_ id: String) -> Int { secretRevisions[id] ?? 0 }

    // MARK: Browsing
    //
    // The panel holds no connection: it connects, reads what it shows and
    // closes. A connection or database stays "on" for as long as the panel
    // shows what it read, or a query tab is connected to it.

    func catalog(_ id: String, database: String?) -> Catalog? {
        catalogs[id]?[database ?? Self.onlyDatabase]
    }

    /// A query tab is connected to it.
    func isLive(_ id: String, database: String? = nil) -> Bool {
        guard let databases = live[id] else { return false }
        guard let database else { return databases.values.contains { $0 > 0 } }
        return (databases[database] ?? 0) > 0
    }

    /// Finds the server's databases and reads the catalog of the one it
    /// lands on, then lets the connection go. Connecting again starts over.
    func connect(_ id: String) {
        guard let connection = saved.connection(id), let driver = driver(of: connection) else { return }
        let attempt = (attempts[id] ?? 0) + 1
        attempts[id] = attempt
        forgetRereads(id)
        catalogs[id] = nil
        states[id] = .connecting
        connecting[id]?.cancel()
        connecting[id] = Task { [weak self] in
            do {
                guard let settings = try await self?.settings(for: id), self?.attempts[id] == attempt else { return }
                let opened = try await Self.connectToBrowse(driver, settings)
                let databases = driver.databaseField == nil ? nil : try await Self.listDatabases(opened)
                let current = driver.databaseField == nil ? nil : opened.database
                let key = current ?? Self.onlyDatabase
                guard let self, self.attempts[id] == attempt else { return await opened.close() }
                self.states[id] = .connected(summary: opened.summary, databases: databases, current: current)
                // A server of databases shows their list, each off until the user
                // turns it on. One without has nothing else to show, so it is read.
                guard databases == nil else { return await opened.close() }
                self.catalogs[id, default: [:]][key] = .loading
                let catalog: Catalog
                do {
                    catalog = .loaded(try await opened.catalog())
                } catch {
                    catalog = .failed(Self.describe(error))
                }
                await opened.close()
                guard self.attempts[id] == attempt, self.catalogs[id]?[key] == .loading else { return }
                self.catalogs[id, default: [:]][key] = catalog
            } catch {
                guard let self, self.attempts[id] == attempt else { return }
                self.states[id] = .failed(Self.describe(error))
            }
        }
    }

    /// Reads a database's catalog on a connection of its own, then closes
    /// it, unless it is read or being read.
    func loadCatalog(_ id: String, database: String?) {
        guard case .connected = state(id), let connection = saved.connection(id),
            let driver = driver(of: connection)
        else { return }
        let key = database ?? Self.onlyDatabase
        // A failed one is tried again; one read or being read is left alone.
        if let known = catalogs[id]?[key] {
            if case .failed = known {} else { return }
        }
        guard driver.capabilities.hasCatalog else {
            catalogs[id, default: [:]][key] = .unavailable("\(driver.name) databases cannot be browsed yet.")
            return
        }
        catalogs[id, default: [:]][key] = .loading
        let attempt = attempts[id] ?? 0
        // Still wanted: not disconnected, and the database not closed since.
        let wanted = { @MainActor [weak self] in
            self?.attempts[id] == attempt && self?.catalogs[id]?[key] == .loading
        }
        Task { [weak self] in
            do {
                guard var settings = try await self?.settings(for: id), wanted() else { return }
                if let field = driver.databaseField, let database { settings[field] = database }
                let opened = try await driver.open(settings)
                let catalog = try await Self.readCatalog(opened)
                guard let self, wanted() else { return }
                self.catalogs[id, default: [:]][key] = .loaded(catalog)
            } catch {
                guard let self, wanted() else { return }
                self.catalogs[id, default: [:]][key] = .failed(Self.describe(error))
            }
        }
    }

    /// Asks a database something on a connection of its own.
    func withConnection<T: Sendable>(
        _ id: String, database: String?, _ ask: @MainActor (any DatabaseConnection) async throws -> T
    ) async throws -> T {
        let opened = try await open(id, database: database)
        do {
            let answer = try await ask(opened)
            await opened.close()
            return answer
        } catch {
            await opened.close()
            throw error
        }
    }

    /// Asks a database something on a connection of its own that can change
    /// nothing and keeps the server busy for a moment at most. It does not
    /// see a tab's temporary tables or what a tab has not committed.
    private func look<T: Sendable>(
        _ id: String, database: String?, schema: String? = nil,
        _ ask: @MainActor (any DatabaseConnection) async throws -> T
    ) async throws -> T {
        try await withConnection(id, database: database) { opened in
            try await opened.restrict(to: ReadLimits())
            if let schema { try await opened.setSchema(schema) }
            return try await ask(opened)
        }
    }

    /// How much a table holds.
    func statistics(_ id: String, database: String?, of table: CatalogObject) async throws -> TableStatistics {
        try await look(id, database: database) { try await $0.statistics(of: table) }
    }

    /// The tables of a schema, with their sizes and what else the driver says of each.
    func tables(_ id: String, database: String?, schema: String?) async throws -> TableList {
        try await look(id, database: database) { try await $0.tables(inSchema: schema) }
    }

    /// Another number each time a database may hold something else than before.
    func revision(_ id: String, database: String?) -> Int {
        revisions[id]?[(database ?? Self.onlyDatabase).lowercased()] ?? 0
    }

    private func noteChange(_ id: String, database: String?) {
        revisions[id, default: [:]][(database ?? Self.onlyDatabase).lowercased(), default: 0] += 1
    }

    /// How a statement would be run, with unqualified names in `schema` first.
    func plan(
        _ id: String, database: String?, schema: String?, _ sql: String, values: [SampleValue] = []
    ) async throws -> QueryPlan {
        try await look(id, database: database, schema: schema) { try await $0.plan(sql, values: values) }
    }

    /// A table for a review: no value from a row, in an error either.
    func reviewTable(_ id: String, database: String?, _ table: CatalogObject) async throws(ReviewError) -> ReviewTable {
        let name = saved.connection(id)?.name ?? ""
        do {
            return try await look(id, database: database) { opened in
                ReviewTable(
                    connection: name, table: table, description: try await opened.describe(table),
                    statistics: try await opened.statistics(of: table))
            }
        } catch {
            throw ReviewError(connection: name, error)
        }
    }

    /// A plan for a review: no value from a row, in an error either.
    func reviewPlan(
        _ id: String, database: String?, schema: String?, _ sql: String, values: [SampleValue] = []
    ) async throws(ReviewError) -> ReviewPlan {
        let name = saved.connection(id)?.name ?? ""
        do {
            return ReviewPlan(
                connection: name, plan: try await plan(id, database: database, schema: schema, sql, values: values))
        } catch {
            throw ReviewError(connection: name, error)
        }
    }

    /// The statements that make an object, read on a connection of its own.
    func ddl(_ id: String, database: String?, for object: CatalogObject) async throws -> String {
        try await withConnection(id, database: database) { try await $0.ddl(for: object) }
    }

    /// What a table is made of, and what its server has to make columns
    /// with, on a connection of its own. No table is one still to be made.
    /// Without the second a table can still be designed, so it may be nil.
    func readForDesign(
        _ id: String, database: String?, table: CatalogObject?
    ) async throws -> (description: TableDescription?, choices: ColumnChoices?) {
        let opened = try await open(id, database: database)
        do {
            var description: TableDescription?
            if let table { description = try await opened.describe(table) }
            let choices = try? await opened.columnChoices()
            await opened.close()
            return (description, choices)
        } catch {
            await opened.close()
            throw error
        }
    }

    /// What a database holds, read on a connection of its own. The panel's
    /// tree does not change.
    func readTables(_ id: String, database: String?) async throws -> [CatalogNode] {
        try await Self.readCatalog(try await open(id, database: database))
    }

    /// Runs a statement that changes what a database holds, on a connection
    /// of its own, then reads the database's catalog again. Returns once the
    /// statement is done; the tree follows. `check` is asked first, on the
    /// same connection: nothing is sent when it throws. `willSend` is called
    /// right before the statement is sent: canceled before that, it never is.
    /// `editsTree` says that the caller puts the change in the tree itself.
    func change(
        _ id: String, database: String?, sql: String,
        editsTree: Bool = false, willSend: @MainActor () -> Void = {},
        check: @MainActor (any DatabaseConnection) async throws -> Void = { _ in }
    ) async throws {
        try await change(id, database: database, editsTree: editsTree, willSend: willSend) { opened in
            try await check(opened)
            return sql
        }
    }

    /// The same with a statement that the connection is needed to write.
    private func change(
        _ id: String, database: String?, editsTree: Bool = false, willSend: @MainActor () -> Void = {},
        writing write: @MainActor (any DatabaseConnection) async throws -> String
    ) async throws {
        let opened = try await open(id, database: database)
        do {
            let sql = try await write(opened)
            try Task.checkCancellation()
            willSend()
            try await Self.runStoppably(sql, on: opened)
        } catch {
            await opened.close()
            throw error
        }
        reread(id, database: database, on: opened, editsTree: editsTree)
    }

    /// Makes a database, then lists the server's again. Returns its name as
    /// the server lists it, which may be in another case, or nil when the
    /// connection is not on. `willSend` is as for `change`, and `confirm` as for `rename`.
    func createDatabase(
        _ id: String, named name: String, options: [String: String] = [:],
        confirm: @MainActor (String) async -> Bool, willSend: @MainActor () -> Void = {}
    ) async throws -> String? {
        let sql = try savedDriver(id).statement(creatingDatabase: name, options: options)
        try await changeDatabases(id, sql: sql, created: name, willSend: willSend) { opened in
            guard let warning = try await opened.warning(creatingDatabase: name) else { return }
            guard await confirm(warning) else { throw CancellationError() }
        }
        guard case .connected(_, let databases?, _) = state(id) else { return nil }
        return databases.first { $0 == name } ?? databases.first { $0.lowercased() == name.lowercased() }
    }

    /// Drops a database, once the connections of the tabs on it are closed: a
    /// server may refuse, or wait, while anyone is connected. A tab let go of
    /// stays so when the drop then fails, and the error says that.
    func dropDatabase(_ id: String, named name: String, willSend: @MainActor () -> Void = {}) async throws {
        let sql = try savedDriver(id).statement(droppingDatabase: name)
        var hasLetGo = false
        do {
            try await changeDatabases(id, sql: sql, dropped: name, willSend: willSend) { _ in
                let closing = dropUsers(id, database: name)
                hasLetGo = !closing.sessions.isEmpty
                for task in closing.sessions + closing.advice { await task.value }
            }
        } catch var error as DatabaseError where hasLetGo && error.kind != .canceled {
            error.message += "\nThe query tabs on “\(name)” were disconnected."
            throw error
        }
    }

    /// What a new database's options can be set to, by their ids.
    func databaseChoices(_ id: String) async throws -> [String: [ColumnChoices.TableOption.Value]] {
        let opened = try await openServer(id, awayFrom: nil)
        do {
            let choices = try await opened.databaseChoices()
            await opened.close()
            return choices
        } catch {
            await opened.close()
            throw error
        }
    }

    private func savedDriver(_ id: String) throws -> any DatabaseDriver {
        guard let connection = saved.connection(id), let driver = driver(of: connection) else {
            throw DatabaseError(kind: .connection, message: "The connection is no longer there.")
        }
        return driver
    }

    /// `prepare` is waited for once the server is reached: nothing is sent when it throws.
    private func changeDatabases(
        _ id: String, sql: String, created: String? = nil, dropped: String? = nil, willSend: @MainActor () -> Void,
        prepare: @MainActor (any DatabaseConnection) async throws -> Void
    ) async throws {
        let opened = try await openServer(id, awayFrom: dropped)
        let databases: [String]?
        do {
            try await prepare(opened)
            try Task.checkCancellation()
            willSend()
            try await Self.runStoppably(sql, on: opened)
            // Here, and not on a new connection: the settings may name the
            // database that is now gone.
            databases = try? await opened.databases()
        } catch {
            await opened.close()
            throw error
        }
        await opened.close()
        guard case .connected(let summary, let known?, let current) = state(id) else {
            // It may have read the list already, from before the change.
            if state(id) == .connecting { connect(id) }
            return
        }
        // A list being read since before the change does not know of it.
        listRereads[id]?.isOutdated = true
        // Not read, as when a late cancel stopped that instead of the
        // statement: what is known, with the change made to it.
        var listed = databases ?? known.filter { $0 != dropped }
        if databases == nil, let created, !listed.contains(created) {
            listed.insert(created, at: listed.firstIndex { $0 > created } ?? listed.endIndex)
        }
        states[id] = .connected(summary: summary, databases: listed, current: current == dropped ? nil : current)
        if let dropped { catalogs[id]?[dropped] = nil }
    }

    /// A connection to the server for a statement about its databases, on
    /// any but `dropped`. The one the settings name may not be there.
    private func openServer(_ id: String, awayFrom dropped: String?) async throws -> any DatabaseConnection {
        let driver = try savedDriver(id)
        guard var settings = try await settings(for: id), let field = driver.databaseField else {
            throw DatabaseError(kind: .connection, message: "The connection is no longer there.")
        }
        // Once for every try, as in `connectToBrowse`.
        settings = try await driver.tunneled(settings)
        // Without one that every server has, none needs to be named.
        guard let everywhere = driver.serverDatabase else {
            settings[field] = nil
            return try await driver.open(settings)
        }
        var others = [everywhere, ownDatabase(of: id)].compactMap { $0 }
        if case .connected(_, let databases?, _) = state(id) { others += databases }
        var failure: DatabaseError?
        var tried: Set<String> = []
        for database in others where database != dropped && tried.count < 3 && tried.insert(database).inserted {
            try Task.checkCancellation()
            settings[field] = database
            do {
                return try await driver.open(settings)
            } catch let error as DatabaseError where error.refusesOnlyDatabase {
                failure = failure ?? error
            }
        }
        throw failure ?? DatabaseError(kind: .connection, message: "There is no other database to connect to.")
    }

    /// Runs a maintenance statement on a connection of its own, handing over
    /// what the server says as it comes. All of it has been handed over when
    /// this returns or throws. `willSend` is as for `change`.
    func maintain(
        _ id: String, database: String?, sql: String,
        willSend: @MainActor () -> Void = {}, onMessage: @escaping @MainActor (ServerMessage) -> Void
    ) async throws {
        try await withConnection(id, database: database) { opened in
            try Task.checkCancellation()
            willSend()
            // All that wait are handed over in one turn of the main thread. A
            // stream of the messages would take a turn for each, and a server
            // that says a lot would seem to run on long after it was done.
            let waiting = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            let (news, incoming) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            // Not a child of this task: canceled, it would drop the last ones.
            let reading = Task { @MainActor in
                for await _ in news {
                    let messages = waiting.withLock { waiting in
                        defer { waiting = [] }
                        return waiting
                    }
                    messages.forEach(onMessage)
                }
            }
            do {
                try await Self.runStoppably(on: opened) {
                    try await opened.maintain(sql) { message in
                        waiting.withLock { $0.append(message) }
                        incoming.yield()
                    }
                }
            } catch {
                incoming.finish()
                await reading.value
                throw error
            }
            incoming.finish()
            await reading.value
        }
        noteChange(id, database: database)
    }

    /// Gives a table, a view, a function or a procedure another name. The tree has it at once, before the
    /// catalog is read again. `confirm` is asked when the connection has a warning: false throws a
    /// `CancellationError`. `check` is asked right before the statement is sent, which it is not when that throws.
    func rename(
        _ id: String, database: String?, _ object: CatalogObject, to name: String,
        confirm: @MainActor (String) async -> Bool, check: @MainActor () throws -> Void = {}
    ) async throws {
        guard let driver = saved.connection(id).flatMap(driver) else {
            throw DatabaseError(kind: .connection, message: "The connection is no longer there.")
        }
        let statement = try driver.statement(renaming: object, to: name)
        try await change(id, database: database, editsTree: true) { connection in
            let script = try await connection.script(renaming: object, to: name)
            if let warning = try await connection.warning(renaming: object, to: name) {
                guard await confirm(warning) else { throw CancellationError() }
            }
            try check()
            return script ?? statement
        }
        guard case .loaded(var nodes)? = catalog(id, database: database) else { return }
        func rename(in nodes: inout [CatalogNode]) {
            for place in nodes.indices where CatalogObject(nodes[place], schema: object.schema) == object {
                nodes[place].name = name
            }
        }
        if let schema = object.schema {
            for place in nodes.indices where nodes[place].name == schema { rename(in: &nodes[place].children) }
        } else {
            rename(in: &nodes)
        }
        catalogs[id]?[database ?? Self.onlyDatabase] = .loaded(nodes)
    }

    /// Makes a copy of a table beside it. The tree has it at once, before the
    /// catalog is read again. All or nothing: a copy that could not be
    /// finished, or was stopped, is taken away again. `willSend` is as for
    /// `change`, and `confirm` as for `rename`.
    func duplicate(
        _ id: String, database: String?, table: CatalogObject, as copy: TableDuplicate,
        confirm: @MainActor (String) async -> Bool, willSend: @MainActor () -> Void = {}
    ) async throws {
        let opened = try await open(id, database: database)
        do {
            let made = CatalogObject(kind: .table, schema: table.schema, name: copy.name)
            if let warning = try await opened.warning(creating: made) {
                guard await confirm(warning) else { throw CancellationError() }
            }
            let script = try await opened.script(duplicating: table, as: copy)
            if !script.setup.isEmpty { _ = try await opened.run(script.setup, rowLimit: 1) }
            try Task.checkCancellation()
            willSend()
            // Never another table of that name: with one there, `create` fails.
            var isMade = false
            do {
                try await Self.runStoppably(script.create, on: opened)
                isMade = true
                if !script.finish.isEmpty {
                    try Task.checkCancellation()
                    try await Self.runStoppably(script.finish, on: opened)
                }
            } catch {
                // Stopped just as it was done, a statement gives its result with the error.
                if !isMade { isMade = (error as? DatabaseError)?.resultsBefore.isEmpty == false }
                if isMade, !script.undo.isEmpty { try await undo(script.undo, id, database: database, on: opened, after: error) }
                throw error
            }
        } catch {
            await opened.close()
            throw error
        }
        show(copy.name, of: table, id, database: database)
        reread(id, database: database, on: opened, editsTree: true)
    }

    /// Takes a copy away again, on a new connection if its own is gone. Not
    /// to be canceled, so on a task of its own. A cancel meant for what came
    /// before may still arrive, so it is tried more than once.
    private func undo(
        _ sql: String, _ id: String, database: String?, on opened: any DatabaseConnection, after error: any Error
    ) async throws {
        let isUndone = await Task {
            for _ in 0..<3 where (try? await opened.run(sql, rowLimit: 1)) != nil { return true }
            guard let other = try? await open(id, database: database) else { return false }
            let isUndone = (try? await other.run(sql, rowLimit: 1)) != nil
            await other.close()
            return isUndone
        }.value
        guard !isUndone else { return }
        throw DatabaseError(
            kind: .query, message: Self.describe(error),
            detail: "The unfinished copy could not be removed, and may still be there.")
    }

    /// Puts a table's copy in the tree after it, as far as the tree is there.
    private func show(_ copy: String, of table: CatalogObject, _ id: String, database: String?) {
        guard case .loaded(var nodes)? = catalog(id, database: database) else { return }
        func add(to nodes: inout [CatalogNode]) {
            guard !nodes.contains(where: { $0.name == copy && $0.kind == table.kind.rawValue }),
                let place = nodes.firstIndex(where: { $0.kind == table.kind.rawValue && $0.name == table.name })
            else { return }
            var node = nodes[place]
            node.name = copy
            nodes.insert(node, at: place + 1)
        }
        if let schema = table.schema {
            for place in nodes.indices where nodes[place].name == schema { add(to: &nodes[place].children) }
        } else {
            add(to: &nodes)
        }
        catalogs[id]?[database ?? Self.onlyDatabase] = .loaded(nodes)
    }

    /// Reads a database's catalog again, on a connection of its own. The tree
    /// keeps what it shows until the new one is there.
    func reread(_ id: String, database: String?) {
        guard case .loaded? = catalog(id, database: database) else { return loadCatalog(id, database: database) }
        reread(id, database: database, on: nil)
    }

    /// Reads again what some SQL changed, as far as the panel has it. A
    /// database it has not read stays off, but a tab may show what is in it.
    func reread(_ id: String, _ changes: CatalogChanges) {
        let changed = Set(changes.databases.map { $0.lowercased() })
        for database in changed { noteChange(id, database: database) }
        for key in Array((catalogs[id] ?? [:]).keys) where changed.contains(key.lowercased()) {
            rereadKnown(id, key: key)
        }
        if changes.listOfDatabases { rereadDatabases(id) }
    }

    /// One still being read is read again too: it may have been asked for
    /// before the change.
    private func rereadKnown(_ id: String, key: String) {
        reread(id, database: key == Self.onlyDatabase ? nil : key, on: nil)
    }

    /// Reads the server's list of databases again, and forgets the catalogs
    /// of those that are gone. The others stay as they are.
    private func rereadDatabases(_ id: String) {
        guard case .connected(_, .some, _) = state(id), let connection = saved.connection(id),
            let driver = driver(of: connection)
        else { return }
        guard !isWaitedFor(listRereads[id]) else {
            listRereads[id]?.isAskedAgain = true
            return
        }
        lastReread += 1
        let number = lastReread
        listRereads[id] = Reread(number: number)
        Task { [weak self] in
            while true {
                let state: State?
                do {
                    guard let settings = try await self?.settings(for: id) else {
                        if self?.listRereads[id]?.number == number { self?.listRereads[id] = nil }
                        return
                    }
                    let opened = try await Self.connectToBrowse(driver, settings)
                    let databases = try? await opened.databases()
                    await opened.close()
                    // Not allowed to list them: what is shown is as good as it gets.
                    state = databases.map { .connected(summary: opened.summary, databases: $0, current: opened.database) }
                } catch {
                    state = .failed(Self.describe(error))
                }
                guard let self, let reread = self.listRereads[id], reread.number == number else { return }
                var isFailed = false
                if case .failed = state { isFailed = true }
                // One that failed says nothing yet when it is tried again.
                if let state, !reread.isOutdated, !(isFailed && reread.isAskedAgain) {
                    self.states[id] = state
                    if case .connected(_, let databases?, _) = state {
                        self.catalogs[id] = self.catalogs[id]?.filter { databases.contains($0.key) }
                    }
                }
                guard reread.isAskedAgain else {
                    self.listRereads[id] = nil
                    return
                }
                self.listRereads[id] = Reread(number: number)
            }
        }
    }

    /// Whether what the panel shows of a database is being read again.
    func isRereading(_ id: String, database: String?) -> Bool {
        rereads[id]?[database ?? Self.onlyDatabase] != nil
    }

    /// Whether a connection's list of databases is being read again.
    func isRereadingList(_ id: String) -> Bool { listRereads[id] != nil }

    /// What they find is not shown any more, and the next does not wait for them.
    private func forgetRereads(_ id: String) {
        rereads[id] = nil
        listRereads[id] = nil
    }

    /// Whether the next one waits for it, and does not replace it.
    private func isWaitedFor(_ reread: Reread?) -> Bool {
        reread.map { $0.began.duration(to: .now) < rereadPatience } ?? false
    }

    /// `opened` is the connection that just changed the database, if the panel
    /// did that itself: it is read on that one, which is closed either way.
    /// With `editsTree` the tree has that change already, and a read from
    /// before it does not take it back.
    private func reread(_ id: String, database: String?, on opened: (any DatabaseConnection)?, editsTree: Bool = false) {
        noteChange(id, database: database)
        let key = database ?? Self.onlyDatabase
        let isUnderWay = isWaitedFor(rereads[id]?[key])
        guard !isUnderWay, catalogs[id]?[key] != nil,
            saved.connection(id).flatMap(driver)?.capabilities.hasCatalog != false
        else {
            if isUnderWay {
                rereads[id]?[key]?.isAskedAgain = true
                if editsTree { rereads[id]?[key]?.isOutdated = true }
            }
            if let opened { Task { await opened.close() } }
            return
        }
        lastReread += 1
        let number = lastReread
        rereads[id, default: [:]][key] = Reread(number: number)
        Task { [weak self] in
            var changed = opened
            while true {
                let catalog: Catalog
                var isFailed = false
                do {
                    let connection: any DatabaseConnection
                    if let opened = changed {
                        connection = opened
                        changed = nil
                    } else {
                        guard let opened = try await self?.open(id, database: database) else { return }
                        connection = opened
                    }
                    catalog = .loaded(try await Self.readCatalog(connection))
                } catch {
                    catalog = .failed(Self.describe(error))
                    isFailed = true
                }
                // Not when it was turned off since.
                guard let self, let reread = self.rereads[id]?[key], reread.number == number else { return }
                let isShown = self.catalogs[id]?[key] != nil
                // One that failed says nothing yet when it is tried again.
                if isShown, !reread.isOutdated, !(isFailed && reread.isAskedAgain) {
                    self.catalogs[id, default: [:]][key] = catalog
                }
                guard isShown, reread.isAskedAgain else {
                    self.rereads[id]?[key] = nil
                    return
                }
                self.rereads[id]?[key] = Reread(number: number)
            }
        }
    }

    /// Runs a statement that canceling the task is sure to stop, if it is not
    /// done first. A connection drops a cancel that comes just before its
    /// statement starts, and a DROP waiting for a lock would then go through
    /// later, so the cancel is sent until the statement ends.
    private static func runStoppably(_ sql: String, on connection: any DatabaseConnection) async throws {
        try await runStoppably(on: connection) { _ = try await connection.run(sql, rowLimit: 1) }
    }

    private static func runStoppably(
        on connection: any DatabaseConnection, _ run: @escaping @Sendable () async throws -> Void
    ) async throws {
        let isOver = OSAllocatedUnfairLock(initialState: false)
        // Not a child of this task, whose canceling is passed on below.
        let statement = Task {
            defer { isOver.withLock { $0 = true } }
            try await run()
        }
        try await withTaskCancellationHandler {
            try await statement.value
        } onCancel: {
            Task.detached {
                while !isOver.withLock({ $0 }) {
                    connection.cancel()
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    /// A new connection to one of a saved connection's databases.
    func open(_ id: String, database: String?) async throws -> any DatabaseConnection {
        guard let connection = saved.connection(id), let driver = driver(of: connection),
            var settings = try await settings(for: id)
        else { throw DatabaseError(kind: .connection, message: "The connection is no longer there.") }
        if let field = driver.databaseField, let database { settings[field] = database }
        return try await driver.open(settings)
    }

    /// Forgets a database's catalog, and has the tabs on it let go of it.
    func closeDatabase(_ id: String, _ database: String?) {
        catalogs[id]?[database ?? Self.onlyDatabase] = nil
        rereads[id]?[database ?? Self.onlyDatabase] = nil
        dropUsers(id, database: database)
    }

    /// Reads the list of databases and every catalog the panel has again.
    /// What it shows stays until the new is there, and what is open stays open.
    func refresh(_ id: String) {
        guard case .connected = state(id) else { return connect(id) }
        rereadDatabases(id)
        for key in Array((catalogs[id] ?? [:]).keys) { rereadKnown(id, key: key) }
    }

    /// Turns it off: the panel forgets what it read, and tabs on it let go
    /// of their connections. A tab connects again when it next runs.
    func disconnect(_ id: String) {
        attempts[id] = (attempts[id] ?? 0) + 1
        forgetRereads(id)
        connecting.removeValue(forKey: id)?.cancel()
        states[id] = nil
        catalogs[id] = nil
        dropUsers(id, database: nil)
    }

    // MARK: Query tabs

    /// A tab runs on a saved connection; it hears when to let go.
    func register(_ user: SavedConnectionUser) {
        users.add(user)
    }

    func sessionOpened(_ id: String, database: String?) {
        live[id, default: [:]][database ?? Self.onlyDatabase, default: 0] += 1
    }

    func sessionClosed(_ id: String, database: String?) {
        let key = database ?? Self.onlyDatabase
        guard let count = live[id]?[key], count > 0 else { return }
        live[id]?[key] = count == 1 ? nil : count - 1
        if live[id]?.isEmpty == true { live[id] = nil }
    }

    /// Returns the closing of each connection there was: the tabs' own, and those for advice, also of tabs that are elsewhere now.
    @discardableResult
    private func dropUsers(_ id: String, database: String?) -> (sessions: [Task<Void, Never>], advice: [Task<Void, Never>]) {
        var closing: (sessions: [Task<Void, Never>], advice: [Task<Void, Never>]) = ([], [])
        for case let user as SavedConnectionUser in users.allObjects {
            if let task = user.stopAdvice(on: id, database: database) { closing.advice.append(task) }
            guard user.savedConnectionID == id, database == nil || user.connectedDatabase == database else { continue }
            if let task = user.letGoOfConnection() { closing.sessions.append(task) }
        }
        return closing
    }

    static func readCatalog(_ opened: any DatabaseConnection) async throws -> [CatalogNode] {
        do {
            let catalog = try await opened.catalog()
            await opened.close()
            return catalog
        } catch {
            await opened.close()
            throw error
        }
    }

    /// Connects as the settings say; when they name no database and the
    /// driver's default one is missing, connects to the one every server has.
    static func connectToBrowse(
        _ driver: any DatabaseDriver, _ settings: ConnectionSettings
    ) async throws -> any DatabaseConnection {
        // Once for both tries: a tunnel that fails has nothing to do with the database.
        let settings = try await driver.tunneled(settings)
        do {
            return try await driver.open(settings)
        } catch let error as DatabaseError where error.kind == .connection && !error.wasWaitedFor {
            guard let field = driver.databaseField, settings[field] == nil, let fallback = driver.serverDatabase else {
                throw error
            }
            var settings = settings
            settings[field] = fallback
            guard let opened = try? await driver.open(settings) else { throw error }
            return opened
        }
    }

    /// The server's databases. One that does not let the user list them still has the one it is on. But
    /// a list can take a connection of its own, and when that fails nothing is known of the others: then it closes `opened` and throws.
    static func listDatabases(_ opened: any DatabaseConnection) async throws -> [String] {
        do {
            return try await opened.databases()
        } catch let error as DatabaseError where error.kind == .connection {
            await opened.close()
            throw error
        } catch {
            return [opened.database].compactMap { $0 }
        }
    }

    /// Waits for the secrets saved so far to be in the Keychain.
    func flushSecrets() { secrets.flush() }

    /// Writes what is waiting to be written and closes every open
    /// connection, when the app quits.
    func stop() {
        file?.flush()
        flushSecrets()
        for id in Array(states.keys) { disconnect(id) }
    }

    /// Connects to what a sheet holds, to see whether it works. Gives the
    /// connection's summary, or throws.
    static func test(_ driver: any DatabaseDriver, _ settings: ConnectionSettings) async throws -> String {
        let opened = try await driver.open(settings)
        let summary = opened.summary
        await opened.close()
        return summary
    }

    static func describe(_ error: any Error) -> String {
        guard let error = error as? DatabaseError else { return String(describing: error) }
        return [error.message, error.detail, error.hint].compactMap { $0 }.joined(separator: "\n")
    }

    // MARK: Private

    private func account(_ id: String, _ field: String) -> String { "\(id).\(field)" }

    private func write() {
        file?.write(saved.encoded())
    }

    private func loaded(_ updated: SavedConnections) {
        guard updated != saved else { return }
        for gone in saved.connections where updated.connection(gone.id) == nil {
            disconnect(gone.id)
            secrets.forget { $0.hasPrefix(account(gone.id, "")) }
        }
        saved = updated
    }
}
