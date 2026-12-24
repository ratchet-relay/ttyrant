import Foundation

/// A script with places for values. Bash runs it, or what its `#!` line names.
public struct MacroCommand: MacroText, Codable, Equatable, Sendable {
    public var text: String
    public var arguments: [MacroArgument]

    public init(text: String = "", arguments: [MacroArgument] = []) {
        self.text = text
        self.arguments = arguments
    }

    /// What its `#!` line names, or nil when bash runs it.
    public var interpreter: String? {
        guard text.hasPrefix("#!") else { return nil }
        let name = text.dropFirst(2).prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// Whether what runs it quotes as bash does.
    private var isShell: Bool {
        guard let words = interpreter?.split(separator: " ") else { return true }
        return words.contains { ["bash", "sh", "zsh", "dash", "ksh"].contains($0.split(separator: "/").last.map(String.init)) }
    }

    /// The script with the values in it, by argument id. A value is never looked in for places.
    public func filled(_ values: [String: String], home: String = NSHomeDirectory()) -> String {
        // Bash takes the carriage return of a pasted line for a part of it.
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        let (known, secrets) = (byVariable, secretVariables)
        let result = NSMutableString(string: text)
        for place in BashText(text).places.reversed() {
            guard let argument = known[place.variable] else { continue }
            let written = argument.written(values[argument.id] ?? "", at: place, secret: secrets[argument.id], home: home)
            result.replaceCharacters(in: place.range, with: written)
        }
        return result as String
    }

    /// The variable each secret argument's value is in, by the argument's id.
    private var secretVariables: [String: String] {
        let secrets = arguments.filter { $0.value == .secret }
        return Dictionary(
            secrets.enumerated().map { ($0.element.id, "TTYRANT_SECRET_\($0.offset + 1)") }, uniquingKeysWith: { first, _ in first })
    }

    /// What the script needs in its environment: the secret values, by the variables it names.
    public func environment(_ values: [String: String]) -> [String: String] {
        var environment: [String: String] = [:]
        // All of them: one left empty must not be one of the same name from elsewhere.
        for (id, variable) in secretVariables { environment[variable] = values[id] ?? "" }
        return environment
    }

    /// Why a value cannot go where an argument stands in the script, and what to do about it.
    public func problem(_ argument: MacroArgument) -> String? {
        if argument.value == .flag {
            let flag = (argument.flag ?? "").trimmingCharacters(in: .whitespaces)
            return flag.isEmpty ? "Write what it puts in the script when it is on, such as --dry-run." : nil
        }
        guard argument.value == .text || argument.value == .secret else { return nil }
        let written = argument.placeholder
        let places = BashText(text).places.filter { $0.variable == argument.variable && $0.context != .comment }
        if !isShell, !places.isEmpty {
            return argument.value == .secret
                ? "A secret can only go in a shell script."
                : "Only a shell script can have the value quoted for it. Choose Shell code, which goes in as typed."
        }
        for place in places {
            if let before = place.before { return "Remove the \(before) right before \(written). It would undo the quotes added for you." }
            if place.joinsVariable { return "Write the variable right before \(written) with braces, as ${name}." }
            if place.context == .unsupported {
                return "\(written) cannot be filled in inside `…`, ${…} or $'…'. For a command, write $(…) in place of `…`."
            }
            if argument.value == .secret, place.context == .single || place.context == .literalHeredoc {
                return "A secret cannot go where the shell reads nothing. Use double quotes in place of single ones."
            }
        }
        return nil
    }
}

extension MacroArgument {
    /// What goes in a script for a value; for a secret, the variable that holds it.
    fileprivate func written(_ value: String, at place: BashText.Place, secret: String?, home: String) -> String {
        switch self.value {
        case .flag: return value == Self.on ? flag ?? "" : ""
        case .shell, .sql, .number: return value
        case .secret:
            // The same in every shell. The quotes keep it one word.
            return secret.map { place.context == .plain ? "\"$\($0)\"" : "${\($0)}" } ?? ""
        case .text: break
        }
        let value = value == "~" ? home : value.hasPrefix("~/") ? home + value.dropFirst() : value
        switch place.context {
        case .plain: return place.isByRedirection ? ShellQuoting.quoted(value) : ShellQuoting.word(value)
        case .double: return ShellQuoting.escaped(value, "\\\"$`")
        case .heredoc: return ShellQuoting.escaped(value, "\\$`")
        case .single: return String(ShellQuoting.quoted(value).dropFirst().dropLast())
        case .literalHeredoc, .comment, .unsupported: return value
        }
    }
}

public enum ShellQuoting {
    /// Text as one word that a shell hands on as it is.
    static func quoted(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        // By scalar: a quote with an accent combined onto it is one Character.
        for scalar in text.unicodeScalars {
            if scalar == "'" { result.append(contentsOf: "'\\''".unicodeScalars) } else { result.append(scalar) }
        }
        return "'" + String(result) + "'"
    }

    /// The same, without quotes when nothing in it needs them.
    public static func word(_ text: String) -> String {
        let plain = !text.isEmpty && text.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "/._-+@:,".unicodeScalars.contains($0))
        }
        return plain ? text : quoted(text)
    }

    static func escaped(_ text: String, _ special: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if special.unicodeScalars.contains(scalar) { result.append("\\") }
            result.append(scalar)
        }
        return String(result)
    }
}
