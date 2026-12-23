import Foundation

/// A function or a procedure as it is now, to be edited.
public struct RoutineDefinition: Equatable, Sendable {
    /// The statements that make it, as `DatabaseConnection.ddl` gives them.
    public var sql: String
    /// Statements that give a session the settings it was made with, which it
    /// runs with ever after. Empty where a changed one keeps them by itself.
    public var settings: [String]
    /// What is lost with the old one when a changed one takes its place.
    public var warnings: [String]

    public init(sql: String, settings: [String] = [], warnings: [String] = []) {
        self.sql = sql
        self.settings = settings
        self.warnings = warnings
    }
}

/// An argument in a call to be filled in.
public struct CallArgument: Equatable, Sendable {
    /// SQL that stands for it until the user writes over it.
    public var value: String
    /// What it is, for a comment beside it.
    public var note: String

    public init(_ value: String, note: String) {
        self.value = value
        // On one line: what is after it would be no comment.
        self.note = note.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// The call, an argument to a line. `opening` is what comes before the
    /// parentheses.
    public static func call(_ opening: String, _ arguments: [CallArgument]) -> String {
        guard !arguments.isEmpty else { return "\(opening)();\n" }
        let lines = arguments.enumerated().map { place, argument in
            let comma = place < arguments.count - 1 ? "," : ""
            return "    \(argument.value)\(comma)" + (argument.note.isEmpty ? "" : " -- \(argument.note)")
        }
        return "\(opening)(\n\(lines.joined(separator: "\n"))\n);\n"
    }
}

extension String {
    /// Without the semicolons and the space at its end.
    public var withoutLastSemicolon: String {
        var text = self[...]
        while let last = text.last, last == ";" || last.isWhitespace { text.removeLast() }
        return String(text)
    }
}
