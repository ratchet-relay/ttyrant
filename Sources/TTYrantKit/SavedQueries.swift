import Foundation

/// A query kept in a file: the saved connection and the database it belongs
/// to, and its name there.
public struct SavedQuery: Hashable, Sendable {
    /// The connection's id, not its name: renaming one keeps its queries.
    public var connection: String
    /// Empty for a connection whose server has no databases to choose from.
    public var database: String
    public var name: String

    public init(connection: String, database: String, name: String) {
        self.connection = connection
        self.database = database
        self.name = name
    }

    /// Why a name cannot be a query's, or nil when it can.
    public static func problem(withName name: String) -> String? {
        if name.isEmpty { return "Type a name for the query." }
        if name.hasPrefix(".") { return "A name cannot start with a period." }
        if name.contains("/") { return "A name cannot contain a slash." }
        return nil
    }
}

/// The saved queries on disk: `<root>/<connection id>/<database>/<name>.sql`,
/// each the whole text of a query tab.
public struct SavedQueryFiles: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func folder(connection: String, database: String) -> URL {
        root.appendingPathComponent(Self.component(connection), isDirectory: true)
            .appendingPathComponent(Self.component(database), isDirectory: true)
    }

    public func url(_ query: SavedQuery) -> URL {
        folder(connection: query.connection, database: query.database).appendingPathComponent(query.name + ".sql")
    }

    /// The queries of one database, by name as Finder sorts them.
    public func queries(connection: String, database: String) -> [SavedQuery] {
        let folder = folder(connection: connection, database: database)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return files.filter { $0.hasSuffix(".sql") && !$0.hasPrefix(".") }
            .map { SavedQuery(connection: connection, database: database, name: String($0.dropLast(4))) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func exists(_ query: SavedQuery) -> Bool {
        FileManager.default.fileExists(atPath: url(query).path)
    }

    public func text(of query: SavedQuery) throws -> String {
        try String(contentsOf: url(query), encoding: .utf8)
    }

    /// Writes it, over what was there. Its folders are its owner's alone, as
    /// the connections file is.
    public func save(_ text: String, as query: SavedQuery) throws {
        try FileManager.default.createDirectory(
            at: folder(connection: query.connection, database: query.database), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try Data(text.utf8).write(to: url(query), options: .atomic)
    }

    /// A database's name, or a connection's id, as a folder's: anything is
    /// allowed in one, and a folder's name can hold no slash nor be `..`. The
    /// empty name is a lone `%`, which no other name turns into.
    static func component(_ name: String) -> String {
        if name.isEmpty { return "%" }
        let escaped = name.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
        return escaped.hasPrefix(".") ? "%2E" + escaped.dropFirst() : escaped
    }
}
