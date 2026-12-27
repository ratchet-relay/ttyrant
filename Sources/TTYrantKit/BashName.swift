import Foundation

/// The command, variable or argument being written at the cursor of a script, to complete it.
public struct BashName: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case command
        /// After `$` or `${`.
        case variable
        /// After `{$`: something the macro asks for.
        case argument
    }

    public struct Item: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// Defined in the script.
            case function
            /// Bash's own, a keyword too.
            case builtin
            case program
            case variable
            case argument
        }

        public var kind: Kind
        public var name: String
        /// What goes in place of `range`.
        public var written: String
        public var detail: String?
        /// How many units after what is written the cursor goes past: the
        /// `}` that was there already, and so is not written.
        public var passes = 0
    }

    public let kind: Kind
    public let typed: String
    /// Where that is, in UTF-16 units.
    public let range: NSRange
    /// Whether a `}` is still to be written after it.
    private let closesBrace: Bool
    /// Whether the `}` that ends it is there already.
    private let hasBrace: Bool
    /// The script, and where in it this starts, with the `$` before it.
    private let text: String
    private let start: Int
    /// Where the outermost quote or brace around it starts, when it is in one.
    private let unclosed: Int?

    /// Nil where none goes: in a comment, in text the shell does not read,
    /// and in the middle of a name. A script that something other than a shell
    /// runs has only arguments.
    public static func at(_ cursor: Int, in text: String) -> BashName? {
        let all = text as NSString
        let written = all.substring(to: cursor)
        let before = Array(written.unicodeScalars)
        let next = cursor < all.length ? Unicode.Scalar(all.character(at: cursor)) : nil
        guard next.map({ !isInName($0) }) ?? true else { return nil }

        var first = before.count
        while first > 0, isInName(before[first - 1]) { first -= 1 }
        let typed = String(String.UnicodeScalarView(before[first...]))
        let isShell = MacroCommand(text: text).isShell
        // Read only where one may be, as this is asked at each key.
        lazy var script = BashText(written)
        func name(_ kind: Kind, _ typed: String, from mark: Int = 0, closesBrace: Bool = false) -> BashName {
            let length = typed.utf16.count
            let start = cursor - length - mark
            return BashName(
                kind: kind, typed: typed, range: NSRange(location: cursor - length, length: length),
                closesBrace: closesBrace && next != "}", hasBrace: closesBrace && next == "}", text: text, start: start,
                // Its own `${` is not around it.
                unclosed: kind == .argument ? nil : script.unclosed.flatMap { $0 < start ? $0 : nil })
        }
        /// Whether `at` has a `$` that is one to the shell.
        func isDollar(_ at: Int) -> Bool {
            var from = at
            while from >= 0, before[from] == "$" { from -= 1 }
            var escapes = 0
            while from - escapes >= 0, before[from - escapes] == "\\" { escapes += 1 }
            // `$$` is a variable of its own, and `\$` is text.
            return (at - from) % 2 == 1 && escapes % 2 == 0
        }

        let startsAsName = typed.first?.isNumber != true
        if first > 1, before[first - 1] == "$", before[first - 2] == "{", first == 2 || before[first - 3] != "$" {
            guard startsAsName else { return nil }
            switch script.ending {
            case _ where !isShell, .commands, .text(_, takesArguments: true): return name(.argument, typed, from: 2, closesBrace: true)
            default: return nil
            }
        }
        guard isShell else { return nil }

        var brace = first - 1
        // `${#name}` and `${!name}`.
        if brace > 1, before[brace] == "#" || before[brace] == "!" { brace -= 1 }
        let isBraced = brace > 0 && before[brace] == "{" && before[brace - 1] == "$"
        if isBraced || first > 0 && before[first - 1] == "$" {
            let dollar = isBraced ? brace - 1 : first - 1
            guard startsAsName, isDollar(dollar) else { return nil }
            switch script.ending {
            case .commands, .text(expands: true, _): return name(.variable, typed, from: first - dollar, closesBrace: isBraced)
            default: return nil
            }
        }

        guard let last = before.last, isInName(last) || ".+@:%-".unicodeScalars.contains(last), script.ending == .commands,
            let word = script.openWord, word.isCommand, isPlain(word.text),
            next.map({ !"-./=+:@%~$\\".unicodeScalars.contains($0) }) ?? true
        else { return nil }
        return name(.command, word.text)
    }

    /// What it can go on with. `programs` and `exported` are what the shell
    /// has, as `UserShell` gives them: in order, and only names that can be
    /// written as they are. There are thousands, and this is asked at each key.
    public func items(programs: [String], exported: [String], arguments: [MacroArgument]) -> [Item] {
        var seen: Set<String> = []
        let start = typed.utf8.map(Self.lowercased)
        func fits(_ name: String) -> Bool { name.utf8.lazy.map(Self.lowercased).starts(with: start) }
        /// Those of the script that fit, each once: sorting takes long.
        func sorted(_ names: [String]) -> [String] {
            var met: Set<String> = []
            return Self.inOrder(names.filter { fits($0) && met.insert($0).inserted })
        }
        func items(_ kind: Item.Kind, _ names: [String]) -> [Item] {
            names.filter { fits($0) && seen.insert($0).inserted }
                .map { Item(kind: kind, name: $0, written: $0 + (closesBrace ? "}" : ""), passes: hasBrace ? 1 : 0) }
        }
        switch kind {
        case .command:
            return items(.function, sorted(defined.functions).filter(Self.isPlain)) + items(.builtin, Self.builtins)
                + items(.program, programs)
        case .variable:
            return items(.variable, sorted(defined.variables)) + items(.variable, exported)
        case .argument:
            let names = Dictionary(arguments.map { ($0.variable, $0.name) }, uniquingKeysWith: { first, _ in first })
            return items(.argument, Self.inOrder(arguments.map(\.variable).filter { !$0.isEmpty })).map {
                var item = $0
                item.detail = names[$0.name].flatMap { $0.isEmpty ? nil : $0 }
                return item
            }
        }
    }

    /// What the script defines, before the cursor or after it.
    private var defined: (functions: [String], variables: [String]) {
        let all = text as NSString
        let line = all.lineRange(for: NSRange(location: start, length: 0))
        guard let unclosed, unclosed >= line.location else {
            let whole = BashText(all.replacingCharacters(in: NSRange(location: start, length: NSMaxRange(range) - start), with: ""))
            return (whole.functions, whole.variables)
        }
        // A quote still to be closed would take the lines below for its text.
        let before = BashText(all.substring(to: start))
        let after = BashText(all.substring(from: NSMaxRange(line)))
        return (before.functions + after.functions, before.variables + after.variables)
    }

    private static func isInName(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar.isASCII && scalar.properties.numericType != nil || scalar.properties.isAlphabetic
    }

    /// All of these names are ASCII.
    private static func lowercased(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }

    static func inOrder(_ names: [String]) -> [String] { names.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    /// Whether the shell takes it as it is, and for a command.
    static func isPlain(_ name: String) -> Bool {
        guard let first = name.utf8.first, !".+@:%-".utf8.contains(first) else { return false }
        return name.utf8.allSatisfy {
            switch $0 {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                UInt8(ascii: "_"): true
            default: ".+@:%-".utf8.contains($0)
            }
        }
    }

    /// Those of the bash that comes with macOS, without the ones that are signs.
    static let builtins = [
        "alias", "bg", "bind", "break", "builtin", "caller", "case", "cd", "command", "compgen", "complete", "continue", "declare",
        "dirs", "disown", "do", "done", "echo", "elif", "else", "enable", "esac", "eval", "exec", "exit", "export", "false", "fc", "fg",
        "fi", "for", "function", "getopts", "hash", "help", "history", "if", "jobs", "kill", "let", "local", "logout", "popd", "printf",
        "pushd", "pwd", "read", "readonly", "return", "select", "set", "shift", "shopt", "source", "suspend", "test", "then", "time",
        "times", "trap", "true", "type", "typeset", "ulimit", "umask", "unalias", "unset", "until", "wait", "while",
    ]
}
