import Foundation
import Testing
import TTYrantKit

@Suite struct SavedConnectionsTests {
    @Test func survivesARoundTripThroughItsFile() {
        let saved = SavedConnections([
            SavedConnection(id: "a", name: "Local", driver: "postgres", values: ["host": "localhost"]),
            SavedConnection(id: "b", name: "Elsewhere", driver: "sqlite", values: ["path": "/tmp/x.db"]),
        ])
        #expect(SavedConnections(json: saved.encoded()) == saved)
    }

    @Test func aMissingOrBrokenFileMeansNone() {
        #expect(SavedConnections(json: nil).connections.isEmpty)
        #expect(SavedConnections(json: Data("not json".utf8)).connections.isEmpty)
    }

    /// One bad entry does not take the others with it.
    @Test func aBrokenEntryIsSkipped() {
        let json = """
            {"connections": [
              {"id": "a", "name": "Good", "driver": "postgres", "values": {}},
              {"id": "b", "name": 3},
              {"id": "c", "name": "Unknown driver", "driver": "oracle", "values": {}}
            ]}
            """
        let saved = SavedConnections(json: Data(json.utf8))
        #expect(saved.connections.map(\.id) == ["a", "c"])
    }

    @Test func savingReplacesInPlaceOrAppends() {
        var saved = SavedConnections([
            SavedConnection(id: "a", name: "One", driver: "postgres"),
            SavedConnection(id: "b", name: "Two", driver: "postgres"),
        ])
        saved.save(SavedConnection(id: "a", name: "First", driver: "postgres"))
        saved.save(SavedConnection(id: "c", name: "Three", driver: "postgres"))
        #expect(saved.connections.map(\.name) == ["First", "Two", "Three"])
        saved.remove("b")
        #expect(saved.connections.map(\.id) == ["a", "c"])
    }

    @Test func aDuplicateGetsItsOwnIdAndAnUnusedName() {
        let original = SavedConnection(id: "a", name: "Prod", driver: "postgres", values: ["host": "db"])
        let others = [original, SavedConnection(name: "Prod copy", driver: "postgres")]
        let copy = original.duplicated(among: others)
        #expect(copy.id != original.id)
        #expect(copy.name == "Prod copy 2")
        #expect(copy.values == original.values)
    }
}
