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
    /// What it defines and sets, in the order it does.
    private(set) var functions: [String] = []
    private(set) var variables: [String] = []

    /// What the end of the text is in, for what could be written there.
    enum Ending: Equatable, Sendable {
        case commands, comment
        /// A string, a heredoc or `${…}`: whether a `$name` is read in it, and
        /// whether a macro's value can go there.
        case text(expands: Bool, takesArguments: Bool)
    }
    private(set) var ending = Ending.commands
    /// Where the outermost quote or `${` that is not closed starts, in UTF-16 units.
    private(set) var unclosed: Int?

    public init(_ text: String) {
        var scanner = Scanner(text)
        scanner.commands(isClosed: false)
        marks = scanner.marks
        places = scanner.places
        openWord = scanner.openWord
        folders = scanner.folders
        functions = scanner.functions
        variables = scanner.variables
        ending = scanner.ending ?? .commands
        unclosed = scanner.unclosed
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
    var functions: [String] = []
    var variables: [String] = []
    var ending: BashText.Ending?
    var unclosed: Int?
    /// Where each `$(…)` is in the strings being read, those of the innermost
    /// last. It is code, which a string's mark leaves out.
    private var substitutions: [[Range<Int>]] = []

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
    /// `String.UnicodeScalarView(scalars)` allocates for each scalar, which took most of a scan.
    private func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var string = ""
        for scalar in scalars { string.unicodeScalars.append(scalar) }
        return string
    }
    private func peek(_ offset: Int = 0) -> Unicode.Scalar? { index + offset < limit ? text[index + offset] : nil }
    private mutating func advance(_ count: Int = 1) { index = min(index + count, limit) }
    /// Says what the text ends in, if it ends here. The innermost says so first.
    private mutating func end(_ ending: BashText.Ending, unclosedFrom start: Int? = nil) {
        guard index == text.count else { return }
        self.ending = self.ending ?? ending
        if let start { unclosed = offsets[start] }
    }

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
                variable: string(text[(index + 2)..<(end - 1)]), range: range(index, end), context: context,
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

    private static let setters: Set<String> = [
        "export", "local", "declare", "typeset", "readonly", "read", "mapfile", "readarray", "getopts", "printf",
    ]

    /// Whether the word just read is followed by `()`, which defines it.
    private var isDefinition: Bool {
        var at = index
        func skipBlanks() { while at < limit, text[at] == " " || text[at] == "\t" { at += 1 } }
        skipBlanks()
        guard at < limit, text[at] == "(" else { return false }
        at += 1
        skipBlanks()
        return at < limit && text[at] == ")"
    }

    /// Reads commands to the end, or past the `)` that closes them. A list is
    /// the words of an array, none of them a command.
    mutating func commands(isClosed: Bool, isList: Bool = false) {
        depth += 1
        defer { depth -= 1 }
        var isCommand = !isList
        var command: String?
        /// Where a `cd` being read goes.
        var folder: String?
        var previous: String?
        /// Right after a `<` or a `>`.
        var isFile = false
        /// The `for`, `select` or `function` whose name comes next.
        var naming: String?
        func endCommand() {
            if command == "cd", depth == 1 { folders.append(folder ?? "~") }
            (isCommand, command, folder, previous, isFile, naming) = (!isList, nil, nil, nil, false, nil)
        }
        /// Inside a `case`, a `)` ends a pattern.
        var cases = 0
        var isPattern = false
        /// The `case`, `for` or `select` whose `in` is still to come.
        var takesIn: String?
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
                end(.comment)
            case "&" where peek(1) == ">": advance()
            case ";", "&", "|":
                // `;;`, `;&` and `;;&` go on with the next pattern.
                if cases > 0, scalar == ";", peek(1) == ";" || peek(1) == "&" { isPattern = true }
                advance()
                endCommand()
            case "(":
                let before = index > 0 ? text[index - 1] : " "
                advance()
                if isPattern { continue }
                if depth < Self.deepest { commands(isClosed: true, isList: before == "=") }
                // `<(…)` is what a command is given, and `a=(…)` changes nothing.
                if before == "<" || before == ">" { isFile = false } else if before != "=" { isCommand = !isList }
            case ")":
                advance()
                if isClosed, cases == 0 { return }
                isPattern = false
                isCommand = !isList
            case ">":
                advance()
                isFile = true
                if let next = peek(), next == ">" || next == "&" || next == "|" { advance() }
            case "<":
                if peek(1) == "<", peek(2) == "<" {
                    advance(3)
                    isFile = true
                } else if peek(1) == "<" {
                    if let heredoc = heredoc() { heredocs.append(heredoc) }
                } else {
                    advance()
                    isFile = true
                    if peek() == "&" { advance() }
                }
            default:
                let start = index
                let position = marks.count
                while let next = peek(), !Self.ends.contains(next) { pass() }
                let word = string(text[start..<index])
                // The innermost ends first.
                if index == text.count, openWord == nil {
                    openWord = .init(text: word, isCommand: isCommand && !isFile && !isPattern, command: isFile ? nil : command)
                }
                if isFile {
                    isFile = false
                    continue
                }
                defer { previous = word }
                if let keyword = naming {
                    naming = nil
                    if keyword == "function" {
                        functions.append(word)
                        isCommand = true
                    } else {
                        set(word)
                    }
                } else if isCommand, Self.beforeCommand.contains(word) {
                    mark(.keyword, start)
                } else if isCommand, Self.otherKeywords.contains(word) {
                    mark(.keyword, start)
                    isCommand = false
                    if word == "case" { cases += 1 } else if word == "esac" { cases = max(0, cases - 1) }
                    if word == "esac" { isPattern = false }
                    takesIn = ["case", "for", "select"].contains(word) ? word : nil
                    naming = ["function", "for", "select"].contains(word) ? word : nil
                } else if let keyword = takesIn, word == "in" {
                    mark(.keyword, start)
                    takesIn = nil
                    isPattern = keyword == "case"
                } else if isCommand, let sign = assignment(start) {
                    mark(.variable, start, at: position, to: sign)
                    set(word)
                } else if word.hasPrefix("-"), word != "-" {
                    let end = text[start..<index].firstIndex { "={'\"$`".unicodeScalars.contains($0) } ?? index
                    mark(.flag, start, at: position, to: end)
                    isCommand = false
                } else if isCommand {
                    mark(.command, start, at: position)
                    if isDefinition { functions.append(word) }
                    (isCommand, command) = (false, word)
                } else {
                    if let command, Self.setters.contains(command) {
                        // The first word of `getopts` is its letters.
                        let isName = command == "printf" ? previous == "-v" : command != "getopts" || folder != nil
                        if isName { set(word) }
                    }
                    folder = folder ?? word
                }
            }
        }
        end(.commands)
    }

    /// Where the `=` is in a word that sets a variable.
    private func assignment(_ start: Int) -> Int? {
        guard start < index, Self.isNameStart(text[start]) else { return nil }
        var at = start
        while at < index, Self.isName(text[at]) { at += 1 }
        if at + 1 < index, text[at] == "+", text[at + 1] == "=" { return at + 1 }
        return at < index && text[at] == "=" ? at : nil
    }

    /// Keeps the name in `name`, `name=value` or `name[1]=value`.
    private mutating func set(_ word: String) {
        let word = Array(word.unicodeScalars)
        guard let first = word.first, Self.isNameStart(first) else { return }
        let end = word.firstIndex { !Self.isName($0) } ?? word.count
        var at = end
        if at < word.count, word[at] == "[", let close = word[at...].firstIndex(of: "]") { at = close + 1 }
        if at + 1 < word.count, word[at] == "+", word[at + 1] == "=" { at += 1 }
        guard at == word.count || word[at] == "=" else { return }
        variables.append(string(word[..<end]))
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

    private mutating func quoted(_ quote: Unicode.Scalar, _ context: BashText.Context, hasEscapes: Bool) {
        let start = index
        let position = marks.count
        advance()
        while let next = peek(), next != quote {
            if !place(context) { advance(hasEscapes && next == "\\" ? 2 : 1) }
        }
        if peek() == nil { end(.text(expands: quote == "`", takesArguments: context != .unsupported), unclosedFrom: start) }
        advance()
        mark(quote == "`" ? .variable : .string, start, at: position)
    }

    private mutating func double() {
        let start = index
        let position = marks.count
        advance()
        substitutions.append([])
        while let next = peek(), next != "\"" { read(.double) }
        if peek() == nil { end(.text(expands: true, takesArguments: true), unclosedFrom: start) }
        advance()
        markString(start, at: position, without: substitutions.removeLast())
    }

    /// Marks a string that ends here, in parts: each `$(…)` in it is code,
    /// with its own marks, and brackets that are closed as they are typed.
    private mutating func markString(_ start: Int, at position: Int, without code: [Range<Int>]) {
        var (from, position) = (start, position)
        for part in code {
            if part.lowerBound > from {
                mark(.string, from, at: position, to: part.lowerBound)
                position += 1
            }
            from = max(from, part.upperBound)
        }
        if from < index { mark(.string, from, at: position) }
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
            if open > 0 { end(.text(expands: true, takesArguments: true), unclosedFrom: start) }
            mark(.variable, start, at: position)
        case "(":
            advance()
            mark(.variable, start)
            if depth < Self.deepest { commands(isClosed: true) }
            if context == .double || context == .heredoc, !substitutions.isEmpty {
                substitutions[substitutions.count - 1].append(start..<index)
            }
        case "{":
            advance()
            var open = 1
            while open > 0, let next = peek() {
                if place(.unsupported) { continue }
                open += next == "{" ? 1 : next == "}" ? -1 : 0
                advance(next == "\\" ? 2 : 1)
            }
            if open > 0 { end(.text(expands: true, takesArguments: false), unclosedFrom: start) }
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
        substitutions.append([])
        while peek() != nil {
            if !heredoc.isLiteral { read(.heredoc) } else if !place(.literalHeredoc) { advance() }
        }
        if after == end { self.end(.text(expands: !heredoc.isLiteral, takesArguments: true)) }
        limit = all
        index = after
        markString(start, at: position, without: substitutions.removeLast())
    }
}

/// Bash as the editors read it.
public struct BashSyntax: TextSyntax {
    public init() {}

    public func read(_ text: String) -> [CodeToken] {
        BashText(text).marks.map { CodeToken(kind: .init($0.kind), range: $0.range) }
    }
}

extension CodeToken.Kind {
    init(_ kind: BashText.Mark.Kind) {
        self =
            switch kind {
            case .keyword: .keyword
            case .command: .command
            case .flag: .option
            case .string: .string
            case .variable: .variable
            case .comment: .comment
            case .placeholder: .parameter
            }
    }
}
