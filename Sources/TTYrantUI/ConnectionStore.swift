import DatabaseDriver
import Foundation
import Observation
import Security
import TTYrantKit

/// Where secrets are kept, by account name. The app uses the Keychain;
/// tests use a dictionary.
protocol SecretStore: AnyObject {
    func secret(_ account: String) -> String?
    /// Nil or empty removes it.
    func setSecret(_ value: String?, for account: String)
}

/// Generic passwords in the login Keychain, under one service.
final class KeychainSecrets: SecretStore {
    private let service: String

    init(service: String = "TTYrant database connection") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func secret(_ account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func setSecret(_ value: String?, for account: String) {
        let query = query(account)
        guard let value, !value.isEmpty else {
            SecItemDelete(query as CFDictionary)
            return
        }
        let data = Data(value.utf8)
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var added = query
            added[kSecValueData as String] = data
            SecItemAdd(added as CFDictionary, nil)
        }
    }
}

/// The saved connections, kept in step with their file, and the ones the
/// Connections panel has open to browse. One for the app: every window's
/// panel shows the same.
@MainActor
@Observable
final class ConnectionStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/connections.json")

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
    }

    /// The catalog key for a driver without databases.
    static let onlyDatabase = ""

    private(set) var saved = SavedConnections()
    /// By connection id; missing means disconnected.
    private(set) var states: [String: State] = [:]
    /// By connection id, then database name (`onlyDatabase` for a driver
    /// without databases); missing means not asked for yet.
    private(set) var catalogs: [String: [String: Catalog]] = [:]

    @ObservationIgnored let registry: DriverRegistry
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var file: WatchedFile?
    @ObservationIgnored private var open: [String: any DatabaseConnection] = [:]
    /// Connections to a server's other databases, by connection id, then database.
    @ObservationIgnored private var others: [String: [String: any DatabaseConnection]] = [:]
    /// Bumped by every connect and disconnect, so a connect that finishes
    /// after the user gave up on it is closed and not shown.
    @ObservationIgnored private var attempts: [String: Int] = [:]

    /// `fileURL` nil keeps everything in memory, for tests.
    init(registry: DriverRegistry = Drivers.registry, secrets: SecretStore = KeychainSecrets(), fileURL: URL? = fileURL) {
        self.registry = registry
        self.secrets = secrets
        self.fileURL = fileURL
    }

    func start() {
        guard let fileURL, file == nil else { return }
        let file = WatchedFile(url: fileURL) { [weak self] data in
            self?.loaded(SavedConnections(json: data))
        }
        self.file = file
        file.start()
    }

    func state(_ id: String) -> State { states[id] ?? .disconnected }

    func driver(of connection: SavedConnection) -> (any DatabaseDriver)? {
        registry.driver(connection.driver)
    }

    // MARK: Editing

    /// Adds or replaces it. Its secret fields go to the Keychain, and only
    /// what the driver calls savable goes to the file. `secrets` holds the
    /// secret fields the user typed: a field left out keeps what was kept.
    func save(_ connection: SavedConnection, secrets typed: [String: String] = [:]) {
        var kept = connection
        if let driver = driver(of: connection) {
            kept.values = driver.savable(ConnectionSettings(connection.values)).values.filter { !$0.value.isEmpty }
            for field in driver.connectionFields where field.kind == .secret {
                if let value = typed[field.id] { secrets.setSecret(value, for: account(connection.id, field.id)) }
            }
        }
        let changed = saved.connection(connection.id).map { $0 != kept } ?? false
        saved.save(kept)
        write()
        // What it was open with is not what it is now.
        if changed || !typed.isEmpty, states[connection.id] != nil { disconnect(connection.id) }
    }

    func remove(_ id: String) {
        guard let connection = saved.connection(id) else { return }
        disconnect(id)
        for field in driver(of: connection)?.connectionFields ?? [] where field.kind == .secret {
            secrets.setSecret(nil, for: account(id, field.id))
        }
        saved.remove(id)
        write()
    }

    @discardableResult
    func duplicate(_ id: String) -> SavedConnection? {
        guard let original = saved.connection(id) else { return nil }
        let copy = original.duplicated(among: saved.connections)
        save(copy, secrets: storedSecrets(id))
        return copy
    }

    /// The secret fields kept for it, by field id.
    func storedSecrets(_ id: String) -> [String: String] {
        guard let connection = saved.connection(id), let driver = driver(of: connection) else { return [:] }
        var found: [String: String] = [:]
        for field in driver.connectionFields where field.kind == .secret {
            found[field.id] = secrets.secret(account(id, field.id))
        }
        return found
    }

    /// Everything a driver needs to connect: the saved fields and the
    /// secrets from the Keychain.
    func settings(for id: String) -> ConnectionSettings? {
        guard let connection = saved.connection(id) else { return nil }
        var values = connection.values
        values.merge(storedSecrets(id)) { _, secret in secret }
        return ConnectionSettings(values)
    }

    // MARK: Browsing

    func catalog(_ id: String, database: String?) -> Catalog? {
        catalogs[id]?[database ?? Self.onlyDatabase]
    }

    /// Connects, finds the server's databases, and reads the catalog of the
    /// one it is on. Connecting again starts over.
    func connect(_ id: String) {
        guard let connection = saved.connection(id), let driver = driver(of: connection),
            let settings = settings(for: id)
        else { return }
        closeOpen(id)
        let attempt = (attempts[id] ?? 0) + 1
        attempts[id] = attempt
        states[id] = .connecting
        Task { [weak self] in
            do {
                let opened = try await Self.connectToBrowse(driver, settings)
                // Not allowed to list them: the one it is on is still there.
                let databases: [String]? =
                    driver.databaseField == nil
                    ? nil : ((try? await opened.databases()) ?? [opened.database].compactMap { $0 })
                guard let self, self.attempts[id] == attempt else { return await opened.close() }
                self.open[id] = opened
                let current = driver.databaseField == nil ? nil : opened.database
                self.states[id] = .connected(summary: opened.summary, databases: databases, current: current)
                self.loadCatalog(id, database: current)
            } catch {
                guard let self, self.attempts[id] == attempt else { return }
                self.states[id] = .failed(Self.describe(error))
            }
        }
    }

    /// Reads a database's catalog, unless it is read or being read. For a
    /// database other than the one connected to, it opens a connection of
    /// its own.
    func loadCatalog(_ id: String, database: String?) {
        guard case .connected(_, _, let current) = state(id), let main = open[id] else { return }
        let key = database ?? Self.onlyDatabase
        // A failed one is tried again; one read or being read is left alone.
        if let known = catalogs[id]?[key] {
            if case .failed = known {} else { return }
        }
        catalogs[id, default: [:]][key] = .loading
        let attempt = attempts[id] ?? 0
        let isMain = database == nil || database == current
        let existing = isMain ? main : others[id]?[key]
        let driver = saved.connection(id).flatMap { self.driver(of: $0) }
        var settings = settings(for: id)
        if let field = driver?.databaseField, let database { settings?[field] = database }
        // Still wanted: not disconnected, and the database not closed since.
        let wanted = { @MainActor [weak self] in
            self?.attempts[id] == attempt && self?.catalogs[id]?[key] == .loading
        }
        Task { [weak self] in
            do {
                let connection: any DatabaseConnection
                if let existing {
                    connection = existing
                } else {
                    guard let driver, let settings else { return }
                    connection = try await driver.connect(settings)
                    guard let self, wanted() else { return await connection.close() }
                    self.others[id, default: [:]][key] = connection
                }
                let catalog = try await connection.catalog()
                guard let self, wanted() else { return }
                self.catalogs[id, default: [:]][key] = .loaded(catalog)
            } catch {
                guard let self, wanted() else { return }
                self.catalogs[id, default: [:]][key] = .failed(Self.describe(error))
            }
        }
    }

    /// Forgets a database's catalog and closes the connection made for it.
    /// The one the connection is on stays connected: the server's list
    /// comes through it.
    func closeDatabase(_ id: String, _ database: String?) {
        let key = database ?? Self.onlyDatabase
        catalogs[id]?[key] = nil
        guard let connection = others[id]?.removeValue(forKey: key) else { return }
        Task { await connection.close() }
    }

    /// Starts over: the list of databases and the catalogs are read again
    /// as the panel shows them.
    func refresh(_ id: String) {
        connect(id)
    }

    func disconnect(_ id: String) {
        attempts[id] = (attempts[id] ?? 0) + 1
        closeOpen(id)
        states[id] = nil
    }

    /// Connects as the settings say; when they name no database and the
    /// driver's default one is missing, connects to the one every server has.
    private static func connectToBrowse(
        _ driver: any DatabaseDriver, _ settings: ConnectionSettings
    ) async throws -> any DatabaseConnection {
        do {
            return try await driver.connect(settings)
        } catch let error as DatabaseError where error.kind == .connection {
            guard let field = driver.databaseField, settings[field] == nil, let fallback = driver.serverDatabase else {
                throw error
            }
            var settings = settings
            settings[field] = fallback
            guard let opened = try? await driver.connect(settings) else { throw error }
            return opened
        }
    }

    /// Writes what is waiting to be written and closes every open
    /// connection, when the app quits.
    func stop() {
        file?.flush()
        for id in Array(states.keys) { disconnect(id) }
    }

    /// Connects to what a sheet holds, to see whether it works. Gives the
    /// connection's summary, or throws.
    static func test(_ driver: any DatabaseDriver, _ settings: ConnectionSettings) async throws -> String {
        let opened = try await driver.connect(settings)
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

    private func closeOpen(_ id: String) {
        let closing = [open.removeValue(forKey: id)].compactMap { $0 }
            + Array((others.removeValue(forKey: id) ?? [:]).values)
        catalogs[id] = nil
        guard !closing.isEmpty else { return }
        Task { for connection in closing { await connection.close() } }
    }

    private func write() {
        file?.write(saved.encoded())
    }

    private func loaded(_ updated: SavedConnections) {
        guard updated != saved else { return }
        for gone in saved.connections where updated.connection(gone.id) == nil { disconnect(gone.id) }
        saved = updated
    }
}
