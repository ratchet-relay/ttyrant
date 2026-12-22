import DatabaseDriver
import TTYrantKit

/// The saved connections, and what the Connections panel has read of those
/// that are on. It looks only at what is in memory: it never connects or
/// reads to find more.
@MainActor
final class DatabaseSearchSource: SearchSource {
    /// The most it lists, to leave room for the other sources.
    static let limit = 50

    private let store: ConnectionStore
    /// Knows which of a catalog the panel lists, and in what folders.
    private let tree: ConnectionsPanelModel
    /// Takes a row's path in the Connections panel and those of the rows above it.
    private let reveal: @MainActor (String, [String]) -> Void

    init(store: ConnectionStore, showsSystemSchemas: Bool, reveal: @escaping @MainActor (String, [String]) -> Void) {
        self.store = store
        self.reveal = reveal
        tree = ConnectionsPanelModel(store: store)
        tree.showsSystemSchemas = showsSystemSchemas
    }

    /// A row that answers the query, made a result only if it is listed.
    private struct Match {
        enum Content {
            case connection(SavedConnection)
            case database(String)
            case node(CatalogNode)
        }
        var content: Content
        var score: SearchScore
        /// The names of what it is in, from the inside out.
        var places: [String]
        var path: String
        var parents: [String]
    }

    func results(for query: SearchQuery) -> [SearchResult] {
        // Not listed until asked for: a server can hold thousands.
        guard !query.isEmpty else { return [] }
        var matches: [Match] = []
        for connection in store.saved.connections { find(query, in: connection, &matches) }
        return matches.enumerated()
            .sorted { $0.element.score == $1.element.score ? $0.offset < $1.offset : $0.element.score > $1.element.score }
            .prefix(Self.limit)
            .map { result($0.element) }
    }

    private func find(_ query: SearchQuery, in connection: SavedConnection, _ matches: inout [Match]) {
        let id = connection.id
        if let score = query.score(object: connection.name, in: []) {
            matches.append(Match(content: .connection(connection), score: score, places: [], path: id, parents: []))
        }
        guard case .connected(_, let databases, _) = store.state(id) else { return }
        guard let databases else {
            return findObjects(query, on: id, database: nil, places: [connection.name], parents: [id], &matches)
        }
        for database in databases {
            let path = "\(id)/\(database)"
            if let score = query.score(object: database, in: [connection.name]) {
                matches.append(Match(
                    content: .database(database), score: score, places: [connection.name], path: path, parents: [id]))
            }
            findObjects(
                query, on: id, database: database, places: [database, connection.name], parents: [id, path], &matches)
        }
    }

    /// Looks in a database's catalog, when it has been read.
    private func findObjects(
        _ query: SearchQuery, on id: String, database: String?, places: [String], parents: [String],
        _ matches: inout [Match]
    ) {
        guard case .loaded(let all)? = store.catalog(id, database: database) else { return }
        let root = "\(id)/\(database ?? "")"
        func find(_ nodes: [CatalogNode], schema: String?, places: [String], path: String, parents: [String]) {
            for folder in tree.folders(nodes, schema: schema, on: id) {
                let folderPath = folder.path(under: path)
                for node in folder.contents(of: nodes) {
                    guard let score = query.score(object: node.name, in: places) else { continue }
                    matches.append(Match(
                        content: .node(node), score: score, places: places, path: "\(folderPath)/\(node.rowName)",
                        parents: parents + [folderPath]))
                }
            }
        }
        let catalog = tree.listed(all, on: id)
        guard tree.hasSchemas(id) else {
            return find(catalog, schema: nil, places: places, path: root, parents: parents)
        }
        for schema in catalog {
            let path = "\(root)/\(schema.name)"
            if let score = query.score(object: schema.name, in: places) {
                matches.append(Match(content: .node(schema), score: score, places: places, path: path, parents: parents))
            }
            find(schema.children, schema: schema.name, places: [schema.name] + places, path: path, parents: parents + [path])
        }
    }

    private func result(_ match: Match) -> SearchResult {
        let (title, icon, kind): (String, Icon, String) =
            switch match.content {
            case .connection(let connection): (connection.name, .driver(connection.driver), "Connection")
            case .database(let name): (name, .database, "Database")
            case .node(let node): (node.title, CatalogIcon.style(node).icon, CatalogIcon.meaning(node))
            }
        var detail = match.places.reversed().joined(separator: " · ")
        if case .connection(let connection) = match.content {
            detail = store.driver(of: connection)?.name ?? connection.driver
        }
        return SearchResult(
            id: "database:" + match.path, title: title, detail: detail, score: match.score, icon: icon, kind: kind
        ) { [reveal] in reveal(match.path, match.parents) }
    }
}
