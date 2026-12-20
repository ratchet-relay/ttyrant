import Foundation

/// A database connection the user named and kept. Its password is not
/// here: the Keychain holds it, under the connection's id.
public struct SavedConnection: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// The id of the driver it was made for, such as `postgres`. Kept even
    /// when this build has no such driver.
    public var driver: String
    /// The driver's connection fields, by field id, without secrets.
    public var values: [String: String]

    public init(id: String = UUID().uuidString, name: String, driver: String, values: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.driver = driver
        self.values = values
    }

    /// A copy under a new id, named as a copy.
    public func duplicated(among others: [SavedConnection]) -> SavedConnection {
        var copy = self
        copy.id = UUID().uuidString
        copy.name = SavedConnections.unusedName("\(name) copy", among: others)
        return copy
    }
}

/// The saved connections, in the order the user sees them, as their file
/// holds them.
public struct SavedConnections: Equatable, Sendable {
    public var connections: [SavedConnection]

    public init(_ connections: [SavedConnection] = []) {
        self.connections = connections
    }

    /// From the file's contents. Missing or unreadable means none; an entry
    /// that cannot be read is skipped, and the rest are kept.
    public init(json: Data?) {
        guard let json,
            let file = try? JSONDecoder().decode(File.self, from: json)
        else {
            self.init()
            return
        }
        self.init(file.connections.compactMap(\.value))
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = File(connections: connections.map { Lenient(value: $0) })
        return ((try? encoder.encode(file)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    public func connection(_ id: String) -> SavedConnection? {
        connections.first { $0.id == id }
    }

    /// Adds it, or replaces the one with its id where that one stands.
    public mutating func save(_ connection: SavedConnection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
    }

    public mutating func remove(_ id: String) {
        connections.removeAll { $0.id == id }
    }

    /// `name`, or `name 2`, `name 3` and on, the first no connection has.
    public static func unusedName(_ name: String, among others: [SavedConnection]) -> String {
        let taken = Set(others.map(\.name))
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }

    private struct File: Codable {
        var connections: [Lenient]
    }

    /// An entry that decodes to nil, not to an error, when it is malformed.
    private struct Lenient: Codable {
        var value: SavedConnection?

        init(value: SavedConnection?) {
            self.value = value
        }

        init(from decoder: any Decoder) throws {
            value = try? SavedConnection(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            try value.encode(to: encoder)
        }
    }
}
