import Foundation

/// Reads a shell command closely enough to say which working trees it
/// commits in or pushes from. Not a shell: what it cannot follow, such as a
/// folder in a variable, it takes to be any tree the command names.
enum ShellCommandReader {
    /// Whether a command commits in the working tree at `root`, takes commits
    /// over into it or pushes from it, or publishes from it in one of the other ways `commands` lists, by
    /// going there (`cd`) or naming it (`git -C`). Reading a tree is not
    /// working in it, and neither is writing about it in a message or a file.
    ///
    /// Each of `commands` is a tool and the words that follow it at once,
    /// such as `gh pr create`. They are data from the manifests of the
    /// plugins that have pull requests: what opens one is theirs to know.
    static func publishes(from root: String, in command: String, commands: [[String]] = []) -> Bool {
        let name = (root as NSString).lastPathComponent
        guard !name.isEmpty, command.contains(name) else { return false }
        let code = withoutHeredocs(command)
        /// Where the command has gone, as it wrote it; nil where it began.
        var folder: String?
        for words in statements(code) {
            var words = words[...]
            while let word = words.first, leading.contains(word) || isAssignment(word) { words.removeFirst() }
            guard let tool = words.popFirst() else { continue }
            var place = folder
            let program = (tool as NSString).lastPathComponent
            switch program {
            case "cd", "pushd":
                folder = words.first { !$0.hasPrefix("-") }.map { joined(folder, $0) }
                continue
            case "git":
                while let option = words.first, option.hasPrefix("-") {
                    words.removeFirst()
                    guard ["-C", "-c", "--git-dir", "--work-tree"].contains(option), let value = words.popFirst() else { continue }
                    if option == "-C" { place = joined(place, value) }
                }
                guard let verb = words.first, working.contains(verb), !words.contains(where: idle.contains) else { continue }
            default:
                guard commands.contains(where: { $0.first == program && words.starts(with: $0.dropFirst()) }) else { continue }
            }
            guard let place else { continue }
            if place.contains("$") || place.contains("`") {
                if GitSnapshot.names(root, in: code) { return true }
            } else if place.split(separator: "/").contains(where: { $0 == name }) {
                return true
            }
        }
        return false
    }

    /// What git does that is work in a tree.
    private static let working: Set<String> = ["commit", "push", "cherry-pick", "revert", "am", "merge", "rebase"]
    /// Options with which it is none: giving up, and catching up with what others did.
    private static let idle: Set<String> = ["--abort", "--quit", "--ff-only"]

    /// Words that may stand before a statement's command.
    private static let leading: Set<String> = [
        "if", "then", "elif", "else", "while", "until", "do", "!", "{", "time", "env", "exec", "command", "sudo",
    ]

    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func joined(_ folder: String?, _ next: String) -> String {
        // From a sibling, `../b` is no longer in the first one.
        guard let folder, !["/", "~", ".."].contains(where: next.hasPrefix) else { return next }
        return folder + "/" + next
    }

    /// The command without the text its heredocs hold.
    private static func withoutHeredocs(_ command: String) -> String {
        var kept: [Substring] = []
        /// The words that end the heredocs being passed over, in order.
        var ends: [String] = []
        for line in command.split(separator: "\n", omittingEmptySubsequences: false) {
            if let end = ends.first {
                if line.trimmingCharacters(in: .whitespaces) == end { ends.removeFirst() }
                continue
            }
            kept.append(line)
            for match in line.matches(of: /(^|[^<])<<-?\s*["'\\]?([A-Za-z_][A-Za-z0-9_]*)/) {
                ends.append(String(match.output.2))
            }
        }
        return kept.joined(separator: "\n")
    }

    /// The statements' words, their quotes taken off.
    private static func statements(_ code: String) -> [[String]] {
        var found: [[String]] = []
        var words: [String] = []
        var word: String?
        var quote: Character?
        var isEscaped = false
        var isComment = false
        func endWord() {
            if let ended = word { words.append(ended) }
            word = nil
        }
        func endStatement() {
            endWord()
            if !words.isEmpty { found.append(words) }
            words = []
        }
        for character in code {
            if isComment {
                guard character == "\n" else { continue }
                isComment = false
            }
            if isEscaped {
                isEscaped = false
                // A line that goes on.
                if character != "\n" { word = (word ?? "") + String(character) }
            } else if character == "\\", quote != "'" {
                isEscaped = true
            } else if let open = quote {
                if character == open { quote = nil } else { word?.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
                word = word ?? ""
            } else if character == "#", word == nil {
                isComment = true
            } else if character == "\n" || ";&|()".contains(character) {
                endStatement()
            } else if character.isWhitespace {
                endWord()
            } else {
                word = (word ?? "") + String(character)
            }
        }
        endStatement()
        return found
    }
}
