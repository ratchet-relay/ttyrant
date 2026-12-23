import Foundation
import Testing
@testable import TTYrantKit

@Suite struct SavedQueriesTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func aQueryIsAFileUnderItsConnectionAndDatabase() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SavedQueryFiles(root: root)
        let query = SavedQuery(connection: "c1", database: "app", name: "late orders")
        #expect(!files.exists(query))
        try files.save("select 'é'\n", as: query)
        #expect(files.url(query).path == root.path + "/c1/app/late orders.sql")
        #expect(try files.text(of: query) == "select 'é'\n")
        try files.save("select 2", as: query)
        #expect(try files.text(of: query) == "select 2")
        let folder = try FileManager.default.attributesOfItem(atPath: root.path)
        #expect(folder[.posixPermissions] as? Int == 0o700)
    }

    @Test func aQueryKeepsItsSchemaBesideItsText() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SavedQueryFiles(root: root)
        let query = SavedQuery(connection: "c", database: "app", name: "q")
        #expect(files.schema(of: query) == nil)
        try files.save("select 1", as: query, schema: "Ventes é")
        #expect(files.schema(of: query) == "Ventes é")
        #expect(try files.text(of: query) == "select 1")
        try files.save("select 2", as: query)
        #expect(files.schema(of: query) == nil)
    }

    @Test func renamingKeepsTheTextAndTheSchemaAndReplacesNothing() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SavedQueryFiles(root: root)
        let orders = SavedQuery(connection: "c", database: "app", name: "orders")
        try files.save("select 1", as: orders, schema: "shop")
        try files.save("keep me", as: SavedQuery(connection: "c", database: "app", name: "other"))
        #expect(files.isTaken("other", besides: orders) && !files.isTaken("free", besides: orders))
        #expect(throws: (any Error).self) { try files.rename(orders, to: "other") }
        #expect(files.queries(connection: "c", database: "app").map(\.name) == ["orders", "other"])

        let late = try files.rename(orders, to: "late")
        #expect(try files.text(of: late) == "select 1")
        #expect(files.schema(of: late) == "shop" && !files.exists(orders))
        // Its own name in capitals is the same file on most disks.
        #expect(!files.isTaken("Late", besides: late))
        _ = try files.rename(late, to: "Late")
        #expect(files.queries(connection: "c", database: "app").map(\.name) == ["Late", "other"])
    }

    @Test func aDuplicateTakesTheFirstFreeName() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SavedQueryFiles(root: root)
        let orders = SavedQuery(connection: "c", database: "app", name: "orders")
        try files.save("select 1", as: orders, schema: "shop")
        #expect(try files.duplicate(orders).name == "orders copy")
        let second = try files.duplicate(orders)
        #expect(second.name == "orders copy 2")
        #expect(try files.text(of: second) == "select 1")
        #expect(files.schema(of: second) == "shop")
    }

    @Test func aDatabaseListsItsOwnQueriesOnly() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SavedQueryFiles(root: root)
        #expect(files.queries(connection: "c", database: "app").isEmpty)
        for name in ["b10", "b2", "a"] { try files.save("", as: SavedQuery(connection: "c", database: "app", name: name)) }
        try files.save("", as: SavedQuery(connection: "c", database: "other", name: "elsewhere"))
        try Data().write(to: files.folder(connection: "c", database: "app").appendingPathComponent("notes.txt"))
        #expect(files.queries(connection: "c", database: "app").map(\.name) == ["a", "b2", "b10"])
    }

    /// A database can be named anything; its folder stays inside the root,
    /// and no two names share one.
    @Test func anyDatabaseNameMakesOneFolderName() {
        let names = ["", "%", "..", ".", "%2E.", "a/b", "a%2Fb", "app"]
        let folders = names.map(SavedQueryFiles.component)
        #expect(folders == ["%", "%25", "%2E.", "%2E", "%252E.", "a%2Fb", "a%252Fb", "app"])
        #expect(Set(folders).count == names.count)
    }

    @Test func someNamesCannotBeAQuerys() {
        for name in ["", ".hidden", "../up", "a/b"] { #expect(SavedQuery.problem(withName: name) != nil) }
        for name in ["late orders", "50% off", "v1.2"] { #expect(SavedQuery.problem(withName: name) == nil) }
    }
}
