import DatabaseDriver
import Foundation

/// The names an editor of a function, a procedure or a trigger completes
/// from: what the Connections panel has read of the database, as in a query tab.
@MainActor
final class EditorNames {
    private let connection: String
    /// As it was asked for; nil for the connection's own.
    private let place: String?
    private weak var store: ConnectionStore?
    /// The Connections panel is to open on this connection and database, and
    /// read what is in it.
    var onNeeded: (String, String?) -> Void = { _, _ in }
    /// Where names without a schema land, once it was asked.
    private var currentSchema: String?
    private var hasAsked = false

    init(connection: String, database: String?, store: ConnectionStore?) {
        self.connection = connection
        place = database
        self.store = store
    }

    private var driver: (any DatabaseDriver)? {
        store.flatMap { store in store.saved.connection(connection).flatMap(store.driver) }
    }
    private var database: String? {
        driver?.databaseField == nil ? nil : place ?? store?.ownDatabase(of: connection)
    }

    var known: SQLCompletion.Names {
        guard let driver else { return .init() }
        var names = SQLCompletion.Names(
            hasSchemas: driver.hasSchemas, schema: currentSchema, database: database, isSystemSchema: driver.isSystemSchema)
        names.routineSyntax = driver.capabilities.routineSyntax
        if case .loaded(let nodes)? = store?.catalog(connection, database: database) { names.catalog = nodes }
        return names
    }

    /// Once the user edits, has the names read where the panel does not have
    /// them. Not the schema of what is edited but the session's is where a
    /// name in its body is looked for.
    func read(for assistance: EditorAssistance) {
        guard assistance.usesNames, !hasAsked, let driver, driver.capabilities.hasCatalog, let store else { return }
        hasAsked = true
        if store.catalog(connection, database: database) == nil {
            if driver.databaseField != nil, database == nil {
                store.connect(connection)
            } else {
                onNeeded(connection, database)
            }
        }
        guard driver.hasSchemas else { return }
        let (connection, place) = (connection, place)
        Task { [weak self] in
            self?.currentSchema = try? await store.withConnection(connection, database: place) { await $0.currentSchema() }
        }
    }
}
