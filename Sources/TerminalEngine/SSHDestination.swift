import Foundation

/// The host an `ssh` command line connects to, as typed: a `~/.ssh/config`
/// alias stays an alias.
public enum SSHDestination {
    /// The options of `ssh` that take a value, from its manual.
    static let optionsWithValue: Set<Character> = [
        "B", "b", "c", "D", "E", "e", "F", "I", "i", "J", "L", "l", "m", "O", "o", "p", "Q", "R", "S", "W", "w",
    ]

    /// The host from `ssh`'s arguments, the program's own name first, or nil
    /// when they name none.
    public static func host(arguments: [String]) -> String? {
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument == "--" { return index < arguments.count ? host(destination: arguments[index]) : nil }
            guard argument.hasPrefix("-"), argument.count > 1 else { return host(destination: argument) }
            // Flags run together, as in `-vA`; one that takes a value takes
            // the rest of the word, or the next argument when none is left.
            for (offset, flag) in argument.dropFirst().enumerated() where optionsWithValue.contains(flag) {
                if offset == argument.count - 2 { index += 1 }
                break
            }
        }
        return nil
    }

    /// The host from a destination: `host`, `user@host` or
    /// `ssh://user@host:port`.
    static func host(destination: String) -> String? {
        var rest = Substring(destination)
        let isURI = rest.hasPrefix("ssh://")
        if isURI { rest = rest.dropFirst("ssh://".count) }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        if isURI {
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                rest = rest[rest.index(after: rest.startIndex)..<close]
            } else if let end = rest.firstIndex(where: { $0 == ":" || $0 == "/" }) {
                rest = rest[..<end]
            }
        }
        return rest.isEmpty ? nil : String(rest)
    }
}
