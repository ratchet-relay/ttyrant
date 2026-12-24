import Foundation

/// The user's macros, as their file holds them.
public struct SavedMacros: Equatable, Sendable {
    public var macros: [Macro]

    public init(_ macros: [Macro] = []) {
        self.macros = macros
    }

    /// From the file's contents. Missing or unreadable means none; an entry
    /// that cannot be read is skipped, and the rest are kept.
    public init(json: Data?) {
        let file = json.flatMap { try? JSONDecoder().decode(File.self, from: $0) }
        self.init(file?.macros.compactMap(\.value) ?? [])
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return ((try? encoder.encode(["macros": macros])) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    /// By name, as the panel lists them.
    public var sorted: [Macro] {
        macros.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public subscript(id: String) -> Macro? { macros.first { $0.id == id } }

    /// Adds it, or replaces the one with its id.
    public mutating func save(_ macro: Macro) {
        if let index = macros.firstIndex(where: { $0.id == macro.id }) {
            macros[index] = macro
        } else {
            macros.append(macro)
        }
    }

    public mutating func remove(_ id: String) {
        macros.removeAll { $0.id == id }
    }

    /// Adds a copy under a name of its own, and returns it.
    public mutating func duplicate(_ id: String) -> Macro? {
        guard var copy = self[id] else { return nil }
        let taken = Set(macros.map(\.name))
        let name = "\(copy.name) copy"
        copy.id = UUID().uuidString
        copy.name = name
        var number = 2
        while taken.contains(copy.name) {
            copy.name = "\(name) \(number)"
            number += 1
        }
        macros.append(copy)
        return copy
    }

    private struct File: Decodable {
        var macros: [Lenient]
    }

    /// An entry that decodes to nil, not to an error, when it is malformed.
    private struct Lenient: Decodable {
        var value: Macro?

        init(from decoder: any Decoder) throws {
            value = try? Macro(from: decoder)
        }
    }
}
