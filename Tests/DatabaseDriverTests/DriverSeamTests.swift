import DatabaseDriver
import Foundation
import Testing

/// A driver with no database behind it. It is here to hold the protocol to
/// its word: what the app needs of a database can be given by something
/// that is not PostgreSQL and imports no client library.
private struct MemoryDriver: DatabaseDriver {
    let tables: [String: [[String?]]]

    var id: String { "memory" }
    var urlSchemes: [String] { ["memory"] }
    var name: String { "In Memory" }
    var connectionFields: [ConnectionField] { [ConnectionField(id: "name", label: "Name")] }
    var dialect: SQLDialect {
        SQLDialect(keywords: ["select", "from"], identifierQuotes: [.init("`", "`"), .init("[", "]")])
    }

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        guard let name = settings["name"] else {
            throw DatabaseError(kind: .connection, message: "A name is needed.")
        }
        return Connection(summary: name, tables: tables)
    }

    private final class Connection: DatabaseConnection {
        let summary: String
        let tables: [String: [[String?]]]

        init(summary: String, tables: [String: [[String?]]]) {
            self.summary = summary
            self.tables = tables
        }

        /// Understands `select from <table>` and nothing else.
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            let words = sql.split(separator: " ")
            guard words.count == 3, words[0] == "select", words[1] == "from", let rows = tables[String(words[2])] else {
                let at = sql.distance(from: sql.startIndex, to: words.last?.startIndex ?? sql.startIndex) + 1
                throw DatabaseError(kind: .query, message: "no such table", position: at)
            }
            return [
                QueryResult(
                    columns: [.init(name: "value", typeName: "text")], rows: Array(rows.prefix(rowLimit)),
                    isCutShort: rows.count > rowLimit, status: "SELECT")
            ]
        }

        func cancel() {}
        func close() async {}

        func catalog() async throws -> [CatalogNode] {
            tables.keys.sorted().map { CatalogNode(name: $0, kind: "table") }
        }
    }
}

@Suite struct DriverSeamTests {
    private let registry = DriverRegistry([MemoryDriver(tables: ["fruit": [["apple"], [nil], ["cherry"]]])])

    @Test func aDriverIsFoundByTheNameSavedConnectionsUse() {
        #expect(registry.driver("memory")?.name == "In Memory")
        // A connection saved for a driver this build lacks is kept and shown as unavailable.
        #expect(registry.driver("oracle") == nil)
    }

    @Test func theAppRunsAQueryKnowingOnlyTheProtocol() async throws {
        let driver = try #require(registry.driver("memory"))
        let connection = try await driver.connect(ConnectionSettings(["name": "pantry"]))
        #expect(connection.summary == "pantry")

        let results = try await connection.run("select from fruit", rowLimit: 2)
        #expect(results.count == 1)
        #expect(results[0].rows == [["apple"], [nil]])
        #expect(results[0].isCutShort)
        #expect(try await connection.catalog() == [CatalogNode(name: "fruit", kind: "table")])
    }

    @Test func anErrorSaysWhereInTheQueryItIs() async throws {
        let connection = try await MemoryDriver(tables: [:]).connect(ConnectionSettings(["name": "empty"]))
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run("select from nothing", rowLimit: 10)
        }
        #expect(error?.kind == .query)
        #expect(error?.position == 13)
    }

    /// A query tab's connection line picks the driver whose URLs it starts like.
    @Test func aURLsSchemeNamesItsDriver() {
        let registry = DriverRegistry([MemoryDriver(tables: [:])])
        #expect(registry.driver(forURL: "  MEMORY://somewhere")?.id == "memory")
        #expect(registry.driver(forURL: "other://somewhere") == nil)
        #expect(registry.driver(forURL: "host=db user=me") == nil)
        #expect(registry.driver(forURL: "") == nil)
    }

    @Test func anEmptyConnectionFieldIsTheSameAsAMissingOne() async {
        var settings = ConnectionSettings(["name": ""])
        #expect(settings["name"] == nil)
        await #expect(throws: DatabaseError.self) { try await MemoryDriver(tables: [:]).connect(settings) }
        settings["name"] = "x"
        #expect(settings["name"] == "x")
    }
}
