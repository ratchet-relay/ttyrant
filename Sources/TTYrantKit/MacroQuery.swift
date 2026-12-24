import Foundation

/// A query with places for values, and where it runs.
public struct MacroQuery: MacroText, Codable, Equatable, Sendable {
    /// The saved connection's id.
    public var connection: String
    /// Nil when none is chosen yet, or for a server that has no such thing.
    public var database: String?
    public var schema: String?
    public var text: String
    public var arguments: [MacroArgument]

    public init(
        connection: String = "", database: String? = nil, schema: String? = nil, text: String = "",
        arguments: [MacroArgument] = []
    ) {
        self.connection = connection
        self.database = database
        self.schema = schema
        self.text = text
        self.arguments = arguments
    }

    /// The query with the values in it, by argument id. `quoted` writes a
    /// text as the database's SQL does. A value is never looked in for places.
    public func filled(_ values: [String: String], quoted: (String) -> String) -> String {
        let known = byVariable
        let result = NSMutableString(string: text)
        for place in MacroPlaceholder.all(in: text).reversed() {
            guard let argument = known[place.variable] else { continue }
            result.replaceCharacters(in: place.range, with: argument.written(values[argument.id] ?? "", quoted: quoted))
        }
        return result as String
    }
}

extension MacroArgument {
    /// What goes in a query for a value.
    func written(_ value: String, quoted: (String) -> String) -> String {
        if value.isEmpty { return "NULL" }
        switch self.value {
        case .number:
            let number = value.trimmingCharacters(in: .whitespaces)
            // After a minus sign, `-5` would start a comment, and `+5` after a plus is another operator.
            return number.hasPrefix("-") || number.hasPrefix("+") ? "(\(number))" : number
        case .sql: return value
        case .text, .shell, .secret, .flag: return quoted(value)
        }
    }
}
