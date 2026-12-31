import DatabaseDriver
import Foundation
import TTYrantKit

/// What makes a query tab a view's: its text is the view's query, and Save
/// puts it in the view.
struct ViewTab: Codable, Equatable {
    /// Nil for one that is not made yet.
    var name: String?
    var database: String?
    var schema: String?
    /// For a new one, what to offer.
    var isMaterialized = false
    /// The view as the database last gave it, to see whether somebody else
    /// has changed it since. Nil when that could not be read.
    var definition: ViewDefinition?

    var title: String { name ?? "New view" }

    /// Where a view is, in words.
    @MainActor
    static func sentence(database: String?, schema: String?, connection: String?, in store: ConnectionStore) -> String {
        let container = [database, schema].compactMap { $0 }.joined(separator: ".")
        let connection = connection.flatMap { store.saved.connection($0) }?.name ?? "a connection that is gone"
        return container.isEmpty ? "On \(connection)" : "In \(container) on \(connection)"
    }

    /// Said where a name without a schema can be another table in a view than in the tab, whose session cannot be put in the view's
    /// schema. Nil where both look in the same one.
    static func schemaWarning(_ schema: String?, session: String?, _ driver: any DatabaseDriver) -> String? {
        guard !driver.capabilities.canSetSchema, let schema, let session, schema != session else { return nil }
        return "Names without a schema: the view looks in “\(schema)” first, this tab in “\(session)”"
    }

    /// What saving puts before the text, on one line: all but a new one's name,
    /// which is asked for then.
    var head: String {
        if let definition { return definition.head.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        if let name { return "CREATE \(isMaterialized ? "MATERIALIZED " : "OR REPLACE ")VIEW \(name) AS" }
        return "CREATE \(isMaterialized ? "MATERIALIZED " : "")VIEW (named when you save) AS"
    }

    private static let key = "view"
    private static let uneditedKey = "viewText"

    /// Itself in a tab's saved settings, with the text there is nothing to
    /// save of: unlike a file's, it cannot be read again when the tab comes back.
    func settings(unedited: String?) -> [String: String] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        var settings = [Self.key: String(decoding: data, as: UTF8.self)]
        settings[Self.uneditedKey] = unedited
        return settings
    }

    static func read(_ settings: [String: String]) -> (ViewTab, unedited: String?)? {
        guard let text = settings[key], let tab = try? JSONDecoder().decode(ViewTab.self, from: Data(text.utf8)) else { return nil }
        return (tab, settings[uneditedKey])
    }
}

extension ViewDefinition {
    /// The query as a tab shows it.
    func text(_ dialect: SQLDialect) -> String { isAsWritten == true ? query : SQLFormatter.format(query, dialect: dialect) }
}

extension QueryText {
    /// The one query a view can be made of, without the semicolon after it.
    static func viewQuery(_ text: String, dialect: SQLDialect) throws -> String {
        guard !SQLScript.hasSeparator(text, dialect: dialect) else {
            throw DatabaseError(kind: .query, message: "A view is one query. Take out the \(dialect.batchSeparator?.uppercased() ?? "") lines.")
        }
        let found = statements(in: text, dialect: dialect)
        guard let query = found.first, found.count == 1 else {
            throw DatabaseError(
                kind: .query,
                message: found.isEmpty ? "There is no query here to make a view of." : "A view is one query, and there are \(found.count) here.")
        }
        if ["create", "alter"].contains(query.words.first) {
            throw DatabaseError(kind: .query, message: "Write only the view's query, such as a SELECT. Saving adds the CREATE VIEW.")
        }
        return query.source
    }

    /// The statement that makes a new view. The query may end in a line
    /// comment, so the semicolon is on a line of its own.
    static func createView(_ view: CatalogObject, as query: String, dialect: SQLDialect) -> String {
        "CREATE \(view.kind.rawValue.uppercased()) \(qualified(view.name, schema: view.schema, in: dialect)) AS\n\(query)\n;\n"
    }
}
