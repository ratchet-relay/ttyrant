import Foundation

/// Something a macro asks for when it runs, which goes where `{$variable}` is in its text.
public struct MacroArgument: Codable, Equatable, Identifiable, Sendable {
    public enum Value: String, Codable, Sendable {
        /// Quoted, whatever is in it.
        case text
        /// In a query.
        case number
        /// In a query. It goes in as typed.
        case sql
        /// In a script. It goes in as typed, for the shell to read.
        case shell
        /// In a script. As `text`, but the script only names a variable that
        /// holds it, so that it is not on screen, in a file or in the shell's history.
        case secret
        /// In a script. On or off: `flag` is put in when it is on, and nothing when it is off.
        case flag = "switch"
    }

    public var id: String
    /// What the user is asked for, in their words.
    public var name: String
    /// What stands for it in the text, as `{$variable}`.
    public var variable: String
    public var value: Value
    /// One that is not may be left empty: it is `NULL` in a query, and an empty text in a script.
    public var isRequired: Bool
    /// What a switch puts in the script when it is on.
    public var flag: String?

    public init(
        id: String = UUID().uuidString, name: String = "", variable: String = "", value: Value = .text, isRequired: Bool = true,
        flag: String? = nil
    ) {
        self.id = id
        self.name = name
        self.variable = variable
        self.value = value
        self.isRequired = isRequired
        self.flag = flag
    }

    /// What a switch's value is when it is on.
    public static let on = "true"

    public var placeholder: String { "{$\(variable)}" }

    /// What to ask for, for one that may have no name yet.
    public var title: String { name.isEmpty ? variable : name }

    public static func isVariable(_ text: String) -> Bool {
        text.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil
    }

    /// A variable made from a name: "User id" is `user_id`.
    public static func variable(for name: String) -> String {
        let words = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "_")
        return words.isEmpty ? "value" : words.first!.isNumber ? "_" + words : words
    }

    public var nameProblem: String? {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? "Give it a name to ask for." : nil
    }

    public func variableProblem(among all: [MacroArgument]) -> String? {
        if !Self.isVariable(variable) { return "A variable is letters, digits and _, and does not start with a digit." }
        return all.contains { $0.id != id && $0.variable == variable } ? "Another argument has this variable." : nil
    }

    /// Why this value cannot be used, or nil.
    public func problem(with value: String) -> String? {
        if self.value == .flag { return nil }
        if value.isEmpty { return isRequired ? "This is required." : nil }
        if Macro.hasControlCharacters(value) { return "It cannot have line breaks or tabs." }
        // Strictly: a looser check would let `1--1` start a comment.
        if self.value == .number,
            value.trimmingCharacters(in: .whitespaces).wholeMatch(of: /[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?/) == nil
        {
            return "This is not a number."
        }
        return nil
    }
}

/// Text with places for the values of its arguments.
public protocol MacroText {
    var text: String { get set }
    var arguments: [MacroArgument] { get set }
}

public struct MacroPlaceholder: Equatable, Sendable {
    public var variable: String
    /// In UTF-16 units.
    public var range: NSRange

    /// Every `{$name}` in a text, in order.
    public static func all(in text: String) -> [MacroPlaceholder] {
        let pattern = try? NSRegularExpression(pattern: #"\{\$([A-Za-z_][A-Za-z0-9_]*)\}"#)
        return (pattern?.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)) ?? []).map {
            MacroPlaceholder(variable: (text as NSString).substring(with: $0.range(at: 1)), range: $0.range)
        }
    }

    /// Whether one is being written at a cursor, in UTF-16 units.
    public static func isBeingWritten(at cursor: Int, of text: String) -> Bool {
        (text as NSString).substring(to: cursor).range(of: #"\{\$[A-Za-z0-9_]*$"#, options: .regularExpression) != nil
    }
}

extension MacroText {
    /// The names in the text that no argument has, each once.
    public var unknownVariables: [String] {
        var seen = Set(arguments.map(\.variable))
        return MacroPlaceholder.all(in: text).map(\.variable).filter { seen.insert($0).inserted }
    }

    public func uses(_ argument: MacroArgument) -> Bool {
        MacroPlaceholder.all(in: text).contains { $0.variable == argument.variable }
    }

    /// Renames a place wherever it is in the text.
    public mutating func rename(variable old: String, to new: String) {
        text = text.replacingOccurrences(of: "{$\(old)}", with: "{$\(new)}")
    }

    var byVariable: [String: MacroArgument] {
        Dictionary(arguments.map { ($0.variable, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
