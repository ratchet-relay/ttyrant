import Foundation

/// A bash script taken apart, without running or expanding anything: what to
/// color, and what is around each `{$variable}` of a macro.
public struct BashText: Sendable {
    public struct Mark: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case keyword, command, flag, string, variable, comment, placeholder }
        public var kind: Kind
        /// In UTF-16 units of the text.
        public var range: NSRange
    }

    /// How the shell reads what is where a value goes.
    enum Context: Equatable, Sendable {
        case plain, double, single, heredoc
        /// One whose end word is quoted: nothing in it is read.
        case literalHeredoc
        case comment
        /// In backquotes, `${…}` or `$'…'`, where quoting takes more than is done here.
        case unsupported
    }

    struct Place: Equatable, Sendable {
        var variable: String
        /// In UTF-16 units of the text.
        var range: NSRange
        var context: Context
        /// A `\` or `$` right before it, which would undo the quoting.
        var before: Character?
        /// Whether a `$name` ends where it starts, and would go on into the value.
        var joinsVariable = false
        /// Whether a redirection is next to it: a bare `2` would name a file descriptor.
        var isByRedirection = false
    }

    /// What to color, a later one over those before it.
    public private(set) var marks: [Mark] = []
    private(set) var places: [Place] = []

    /// A word that goes on to the end of the text.
    struct OpenWord: Equatable, Sendable {
        var text: String
        /// Whether it is where a command goes, or else what command it is given to.
        var isCommand: Bool
        var command: String?
    }
    private(set) var openWord: OpenWord?
    /// Where each `cd` goes, as written, in the order they are in. Not those in parentheses.
    private(set) var folders: [String] = []

    public init(_ text: String) {
        var scanner = Scanner(text)
        scanner.commands(isClosed: false)
        marks = scanner.marks
        places = scanner.places
        openWord = scanner.openWord
        folders = scanner.folders
    }
}

private struct Scanner {
    // By scalar, as a shell reads: a quote with an accent combined onto it is one Character.
    private let text: [Unicode.Scalar]
    private var offsets = [0]
    private var index = 0
    private var limit: Int
    private var depth = 0
    /// Deeper than any script goes, and little enough for a small stack.
    private static let deepest = 25
    private var joinsVariable = false
    var marks: [BashText.Mark] = []
    var places: [BashText.Place] = []
    var openWord: BashText.OpenWord?
    var folders: [String] = []

    private struct Heredoc {
        var end: [Unicode.Scalar]
        var isLiteral: Bool
        var stripsTabs: Bool
    }

    init(_ string: String) {
        text = Array(string.unicodeScalars)
        limit = text.count
        offsets.reserveCapacity(text.count + 1)
        for scalar in text { offsets.append(offsets[offsets.count - 1] + (scalar.value > 0xFFFF ? 2 : 1)) }
    }

    private func range(_ from: Int, _ to: Int) -> NSRange { NSRange(location: offsets[from], length: offsets[to] - offsets[from]) }
    private mutating func mark(_ kind: BashText.Mark.Kind, _ from: Int, at position: Int? = nil, to end: Int? = nil) {
        marks.insert(BashText.Mark(kind: kind, range: range(from, end ?? index)), at: position ?? marks.count)
    }
    private func peek(_ offset: Int = 0) -> Unicode.Scalar? { index + offset < limit ? text[index + offset] : nil }
    private mutating func advance(_ count: Int = 1) { index = min(index + count, limit) }

    private static func isName(_ scalar: Unicode.Scalar) -> Bool { isNameStart(scalar) || ("0"..."9").contains(scalar) }
    private static func isNameStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    // MARK: Values

    /// Where the `{$variable}` that starts `offset` further ends, or nil when none does.
    private func placeholderEnd(_ offset: Int = 0) -> Int? {
        guard peek(offset) == "{", peek(offset + 1) == "$", let first = peek(offset + 2), Self.isNameStart(first) else { return nil }
        var end = index + offset + 3
        while end < limit, Self.isName(text[end]) { end += 1 }
        return end < limit && text[end] == "}" ? end + 1 : nil
    }

    /// Goes past a `{$variable}`, if one is here.
    private mutating func place(_ context: BashText.Context, before: Character? = nil) -> Bool {
        guard let end = placeholderEnd() else { return false }
        let near: [Unicode.Scalar] = ["<", ">", "&"]
        places.append(
            BashText.Place(
                variable: String(String.UnicodeScalarView(text[(index + 2)..<(end - 1)])), range: range(index, end), context: context,
                before: before, joinsVariable: joinsVariable,
                isByRedirection: index > 0 && near.contains(text[index - 1]) || end < text.count && near.contains(text[end])))
        joinsVariable = false
        let start = index
        index = end
        mark(.placeholder, start)
        return true
    }

    // MARK: Commands

    private static let beforeCommand: Set<String> = ["if", "then", "elif", "else", "while", "until", "do", "!", "time", "{"]
    private static let otherKeywords: Set<String> = ["fi", "done", "esac", "}", "for", "select", "case", "function", "[[", "return", "exit"]
    private static let ends: Set<Unicode.Scalar> = [" ", "\t", "\r", "\n", ";", "&", "|", "<", ">", "(", ")"]

    /// Reads commands to the end, or past the `)` that closes them.
    mutating func commands(isClosed: Bool) {
        depth += 1
        defer { depth -= 1 }
        var isCommand = true
        var command: String?
        /// Where a `cd` being read goes.
        var folder: String?
        func endCommand() {
            if command == "cd", depth == 1 { folders.append(folder ?? "~") }
            (isCommand, command, folder) = (true, nil, nil)
        }
        /// Inside a `case`, a `)` ends a pattern.
        var cases = 0
        var takesIn = false
        var heredocs: [Heredoc] = []
        while let scalar = peek() {
            switch scalar {
            case " ", "\t", "\r": advance()
            case "\n":
                advance()
                for heredoc in heredocs { body(heredoc) }
                heredocs = []
                endCommand()
            case "#":
                let start = index
                let position = marks.count
                while let next = peek(), next != "\n" { if !place(.comment) { advance() } }
                mark(.comment, start, at: position)
            case "&" where peek(1) == ">": advance()
            case ";", "&", "|":
                advance()
                endCommand()
            case "(":
                advance()
                if depth < Self.deepest { commands(isClosed: true) }
                isCommand = true
            case ")":
                advance()
                if isClosed, cases == 0 { return }
                isCommand = true
            case ">":
                advance()
                if let next = peek(), next == ">" || next == "&" || next == "|" { advance() }
            case "<":
                if peek(1) == "<", peek(2) == "<" {
                    advance(3)
                } else if peek(1) == "<" {
                    if let heredoc = heredoc() { heredocs.append(heredoc) }
                } else {
                    advance()
                    if peek() == "&" { advance() }
                }
            default:
                let start = index
                let position = marks.count
                while let next = peek(), !Self.ends.contains(next) { pass() }
                let word = String(String.UnicodeScalarView(text[start..<index]))
                // The innermost ends first.
                if index == text.count, openWord == nil { openWord = .init(text: word, isCommand: isCommand, command: command) }
                if isCommand, Self.beforeCommand.contains(word) {
                    mark(.keyword, start)
                } else if isCommand, Self.otherKeywords.contains(word) {
                    mark(.keyword, start)
                    isCommand = false
                    if word == "case" { cases += 1 } else if word == "esac" { cases = max(0, cases - 1) }
                    takesIn = ["case", "for", "select"].contains(word)
                } else if takesIn, word == "in" {
                    mark(.keyword, start)
                    takesIn = false
                } else if isCommand, let name = word.prefixMatch(of: /[A-Za-z_][A-Za-z0-9_]*\+?=/) {
                    mark(.variable, start, at: position, to: start + name.output.unicodeScalars.count - 1)
                } else if word.hasPrefix("-"), word != "-" {
                    let end = text[start..<index].firstIndex { "={'\"$`".unicodeScalars.contains($0) } ?? index
                    mark(.flag, start, at: position, to: end)
                    isCommand = false
                } else if isCommand {
                    mark(.command, start, at: position)
                    (isCommand, command) = (false, word)
                } else if folder == nil {
                    folder = word
                }
            }
        }
    }

    /// Goes past one part of a word: a quoted string, a `$` and its name or code, or one character.
    private mutating func pass() {
        if place(.plain) { return }
        joinsVariable = false
        switch peek() {
        case "\\":
            advance()
            if !place(.plain, before: "\\") { advance() }
        case "'": quoted("'", .single, hasEscapes: false)
        case "\"": double()
        case "`": quoted("`", .unsupported, hasEscapes: true)
        case "$": dollar(.plain)
        default: advance()
        }
    }

    private mutating func quoted(_ end: Unicode.Scalar, _ context: BashText.Context, hasEscapes: Bool) {
        let start = index
        let position = marks.count
        advance()
        while let next = peek(), next != end {
            if !place(context) { advance(hasEscapes && next == "\\" ? 2 : 1) }
        }
        advance()
        mark(end == "`" ? .variable : .string, start, at: position)
    }

    private mutating func double() {
        let start = index
        let position = marks.count
        advance()
        while let next = peek(), next != "\"" { read(.double) }
        advance()
        mark(.string, start, at: position)
    }

    /// One part of text in which only `$`, backquotes and `\` are read.
    private mutating func read(_ context: BashText.Context) {
        if place(context) { return }
        joinsVariable = false
        switch peek() {
        case "\\":
            advance()
            if !place(context, before: "\\") { advance() }
        case "`": quoted("`", .unsupported, hasEscapes: true)
        case "$": dollar(context)
        default: advance()
        }
    }

    private mutating func dollar(_ context: BashText.Context) {
        let start = index
        let position = marks.count
        advance()
        if place(context, before: "$") { return }
        switch peek() {
        case "(" where peek(1) == "(":
            advance(2)
            var open = 2
            while open > 0, let next = peek() {
                if place(.plain) { continue }
                if next == "$", depth < Self.deepest {
                    depth += 1
                    dollar(.plain)
                    depth -= 1
                    joinsVariable = false
                    continue
                }
                open += next == "(" ? 1 : next == ")" ? -1 : 0
                advance()
            }
            mark(.variable, start, at: position)
        case "(":
            advance()
            mark(.variable, start)
            if depth < Self.deepest { commands(isClosed: true) }
        case "{":
            advance()
            var open = 1
            while open > 0, let next = peek() {
                if place(.unsupported) { continue }
                open += next == "{" ? 1 : next == "}" ? -1 : 0
                advance(next == "\\" ? 2 : 1)
            }
            mark(.variable, start, at: position)
        case "'" where context == .plain: quoted("'", .unsupported, hasEscapes: true)
        case let next?:
            if Self.isNameStart(next) {
                while let next = peek(), Self.isName(next) { advance() }
                joinsVariable = placeholderEnd() != nil
            } else if "0123456789@*#?$!-".unicodeScalars.contains(next) {
                advance()
            } else {
                return
            }
            mark(.variable, start)
        case nil: break
        }
    }

    // MARK: Heredocs

    private mutating func heredoc() -> Heredoc? {
        advance(2)
        let stripsTabs = peek() == "-"
        if stripsTabs { advance() }
        while peek() == " " || peek() == "\t" { advance() }
        let start = index
        while let next = peek(), !Self.ends.contains(next) { advance() }
        let quotes = "'\"\\".unicodeScalars
        let word = text[start..<index]
        mark(.string, start)
        guard !word.isEmpty else { return nil }
        return Heredoc(end: word.filter { !quotes.contains($0) }, isLiteral: word.contains(where: quotes.contains), stripsTabs: stripsTabs)
    }

    /// Reads up to the line with its end word, and past it.
    private mutating func body(_ heredoc: Heredoc) {
        var (end, after) = (limit, limit)
        var line = index
        while line < limit {
            let next = text[line..<limit].firstIndex(of: "\n") ?? limit
            var content = text[line..<next]
            if heredoc.stripsTabs { content = content.drop { $0 == "\t" } }
            if content.elementsEqual(heredoc.end) {
                (end, after) = (line, min(next + 1, limit))
                break
            }
            line = next + 1
        }
        let start = index
        let position = marks.count
        let all = limit
        limit = end
        while peek() != nil {
            if !heredoc.isLiteral { read(.heredoc) } else if !place(.literalHeredoc) { advance() }
        }
        limit = all
        index = after
        if start < after { mark(.string, start, at: position) }
    }
}
