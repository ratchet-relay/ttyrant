import Foundation

/// A shell command's own words, without the text it only carries: enough
/// to tell a command that runs a program from one that mentions it.
enum ShellText {
    /// Whether a command opens a pull request with `gh pr create`: run, not
    /// only named in quotes, in a comment or in the text of a here-document.
    static func opensPullRequest(_ command: String) -> Bool {
        guard command.contains("gh") else { return false }
        let run = /(?:^|[\n;&|{!]|\b(?:then|do|else|if|while|until)\s)\s*(?:(?:[A-Za-z_][A-Za-z0-9_]*=\S*|env|command|exec|time|timeout\s+\S+)\s+)*(?:\S*\/)?gh(?:\s+-\S+(?:\s+[^-\s]\S*)?)*\s+pr(?:\s+-\S+(?:\s+[^-\s]\S*)?)*\s+(?:create|new)(?:$|[\s;&|])/
        return scripts(in: command).contains { $0.contains(run) }
    }

    /// Whether a command may change how a pull request stands: `git push`, or
    /// a `gh pr` that does more than read.
    static func changesPullRequest(_ command: String) -> Bool {
        guard command.contains("push") || command.contains("gh") else { return false }
        let push = /(?:^|[\n;&|{!]|\b(?:then|do|else|if|while|until)\s)\s*(?:(?:[A-Za-z_][A-Za-z0-9_]*=\S*|env|command|exec|time|timeout\s+\S+)\s+)*(?:\S*\/)?git(?:\s+-[Cc]\s+\S+|\s+-\S+)*\s+push(?:$|[\s;&|])/
        let pull = /(?:^|[\n;&|{!]|\b(?:then|do|else|if|while|until)\s)\s*(?:(?:[A-Za-z_][A-Za-z0-9_]*=\S*|env|command|exec|time|timeout\s+\S+)\s+)*(?:\S*\/)?gh(?:\s+-\S+(?:\s+[^-\s]\S*)?)*\s+pr(?:\s+-\S+(?:\s+[^-\s]\S*)?)*\s+(?:create|new|merge|close|reopen|ready|edit|review|update-branch|revert)(?:$|[\s;&|])/
        return scripts(in: command).contains { $0.contains(push) || $0.contains(pull) }
    }

    /// The command and each one substituted into it, with a `_` for every
    /// quoted text and substitution.
    static func scripts(in command: String) -> [String] {
        enum Kind { case code, parenthesis, backtick, double }
        let text = Array(withoutHereDocuments(command))
        var open: [(kind: Kind, text: String)] = [(.code, "")]
        var done: [String] = []
        var index = 0
        func close() {
            let last = open.removeLast()
            if last.kind != .double { done.append(last.text) }
            open[open.count - 1].text += "_"
        }
        while index < text.count {
            let character = text[index]
            let next = index + 1 < text.count ? text[index + 1] : nil
            let kind = open[open.count - 1].kind
            index += 1
            switch character {
            case "\\":
                // A line that goes on is one line.
                if kind != .double { open[open.count - 1].text += next == "\n" ? " " : "_" }
                index += 1
            case "\"":
                if kind == .double { close() } else { open.append((.double, "")) }
            case "`":
                if kind == .backtick { close() } else { open.append((.backtick, "")) }
            case "$" where next == "(":
                index += 1
                open.append((.parenthesis, ""))
            case _ where kind == .double:
                break
            case "'":
                index = (text[index...].firstIndex(of: "'") ?? text.count - 1) + 1
                open[open.count - 1].text += "_"
            case "(":
                open.append((.parenthesis, ""))
            case ")":
                // One that nothing opened ends a pattern of a `case`.
                if kind == .parenthesis { close() } else { open[open.count - 1].text += "\n" }
            case "#" where open[open.count - 1].text.last.map(\.isWhitespace) ?? true:
                index = text[index...].firstIndex(of: "\n") ?? text.count
            default:
                open[open.count - 1].text.append(character)
            }
        }
        // What is never closed is taken as it stands.
        return done + open.filter { $0.kind != .double }.map(\.text)
    }

    /// The command without the lines of its here-documents.
    private static func withoutHereDocuments(_ command: String) -> String {
        let lines = command.split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [Substring] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            kept.append(line)
            index += 1
            for match in line.matches(of: /(?:^|[^<])<<-?\s*["'\\]?([A-Za-z_][A-Za-z0-9_]*)/) {
                // Without an end it is not one, such as a `<<` in quotes.
                let end = lines[index...].firstIndex { $0.trimmingCharacters(in: .whitespaces) == match.output.1 }
                if let end { index = end + 1 }
            }
        }
        return kept.joined(separator: "\n")
    }
}
