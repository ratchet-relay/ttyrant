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

    var capabilities: DriverCapabilities { DriverCapabilities(truncateOptions: [.cascade], hasTransactionalDDL: true) }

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
                + [CatalogNode(name: "peel", kind: "function", detail: "text", signature: "fruit text")]
        }

        func describe(_ table: CatalogObject) async throws -> TableDescription {
            guard tables[table.name] != nil else { throw DatabaseError(kind: .query, message: "no such table") }
            return TableDescription(columns: [.init(name: "value", type: "text")])
        }

        func ddl(for object: CatalogObject) async throws -> String {
            if object.kind.isRoutine { return "create function \(object.name)(\(object.signature ?? ""));\n" }
            let columns = try await describe(object).columns.map { "\($0.name) \($0.type)" }
            return "create table \(object.name) (\(columns.joined(separator: ", ")));\n"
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
        #expect(try await connection.catalog().first == CatalogNode(name: "fruit", kind: "table"))
    }

    /// From what the catalog lists to what it is made of and how it is
    /// written, with no word of any one database.
    @Test func whatTheCatalogListsCanBeDescribedAndDefined() async throws {
        let driver = try #require(registry.driver("memory"))
        #expect(driver.capabilities.truncateOptions == [.cascade])
        #expect(driver.capabilities.dropOptions.isEmpty)
        #expect(driver.capabilities.hasTransactionalDDL)

        let connection = try await driver.connect(ConnectionSettings(["name": "pantry"]))
        let objects = try await connection.catalog().compactMap { CatalogObject($0) }
        #expect(objects.map(\.kind) == [.table, .function])
        #expect(objects.map(\.kind.isRoutine) == [false, true])
        #expect(try await connection.describe(objects[0]).columns.map(\.name) == ["value"])
        #expect(try await connection.ddl(for: objects[0]) == "create table fruit (value text);\n")
        #expect(try await connection.ddl(for: objects[1]) == "create function peel(fruit text);\n")
        #expect(CatalogObject(CatalogNode(name: "value", kind: "column")) == nil)
        #expect(CatalogObject(CatalogNode(name: "public", kind: "schema")) == nil)
    }

    /// A driver that says nothing of plans refuses, and is never asked on a
    /// connection that could still change something.
    @Test func aDriverWithoutPlansSaysSo() async throws {
        let driver = MemoryDriver(tables: [:])
        #expect(driver.capabilities.planning == nil && !driver.capabilities.hasTableStatistics && !driver.capabilities.hasTableList)
        let connection = try await driver.connect(ConnectionSettings(["name": "pantry"]))
        let error = await #expect(throws: DatabaseError.self) { try await connection.restrict(to: ReadLimits()) }
        #expect(error?.isMessageFreeOfValues == true)
        await #expect(throws: DatabaseError.self) { try await connection.plan("select from fruit", values: []) }
        await #expect(throws: DatabaseError.self) {
            try await connection.statistics(of: CatalogObject(kind: .table, name: "fruit"))
        }
        await #expect(throws: DatabaseError.self) { try await connection.tables(inSchema: nil) }
    }

    /// A driver that says nothing of editing rows is read-only.
    @Test func aDriverWithoutRowEditingIsReadOnly() async throws {
        let connection = try await MemoryDriver(tables: ["fruit": [["apple"]]]).connect(ConnectionSettings(["name": "pantry"]))
        let result = try #require(try await connection.run("select from fruit", rowLimit: 1).first)
        #expect(try await connection.editability(of: result) == .readOnly("rows cannot be edited here"))
        let rows = EditableRows(table: CatalogObject(kind: .table, name: "fruit"), columns: [nil], key: [])
        await #expect(throws: RowSaveError.self) { try await connection.script(for: [], in: rows) }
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

    @Test func aPageCountsOnlyWhenItsSwitchIsOn() {
        var settings = ConnectionSettings(["ssh-host": "jump"])
        #expect(settings.isOn(.details))
        #expect(!settings.isOn(.ssh) && settings.isOn(.ssl))
        settings.setOn(.ssh, true)
        #expect(settings.isOn(.ssh))
        settings.setOn(.ssh, false)
        #expect(settings == ConnectionSettings(["ssh-host": "jump"]))
    }

    @Test func aFieldSaysWhatIsWrongWithItsValue() {
        func problem(_ field: ConnectionField, _ value: String?, on: Bool = true) -> String? {
            var settings = ConnectionSettings(value.map { [field.id: $0] } ?? [:])
            settings.setOn(.ssh, on)
            return field.problem(in: settings)
        }
        let host = ConnectionField(id: "h", label: "Host", section: .ssh, isRequired: true)
        #expect(problem(host, nil) == "Host is required.")
        #expect(problem(host, "  ") == "Host is required.")
        #expect(problem(host, "db") == nil)
        #expect(problem(host, nil, on: false) == nil)
        let port = ConnectionField(id: "p", label: "Port", kind: .number, section: .ssh)
        for good in [nil, "1", "65535"] { #expect(problem(port, good) == nil) }
        for bad in ["0", "65536", "-1", "x"] { #expect(problem(port, bad) != nil) }
        let file = ConnectionField(id: "f", label: "File", kind: .file, section: .ssh)
        #expect(problem(file, nil) == nil && problem(file, #filePath) == nil)
        #expect(problem(file, "/nonexistent") != nil && problem(file, "/tmp") != nil)
        let conditional = ConnectionField(id: "c", label: "C", condition: .init("a", in: ["b"]), isRequired: true)
        #expect(conditional.problem(in: ConnectionSettings()) == nil)
        #expect(conditional.problem(in: ConnectionSettings(["a": "b"])) != nil)
    }

    @Test func aFilesPathHasItsTildeWrittenOut() {
        let settings = ConnectionSettings(["key": "~/.ssh/id", "other": "/etc/ca.pem", "none": ""])
        #expect(settings.path("key") == NSHomeDirectory() + "/.ssh/id")
        #expect(settings.path("other") == "/etc/ca.pem")
        #expect(settings.path("none") == nil)
    }
}
