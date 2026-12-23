import DatabaseDriver
import Foundation

/// The text of a `CREATE FUNCTION` or `CREATE PROCEDURE` statement, and where
/// in it each thing is that a field shows. A field's change is written into
/// the text there, and leaves the rest as the user has it.
struct RoutineStatement {
    private(set) var text: String { didSet { outline = Outline(text, dialect, syntax) } }
    let dialect: SQLDialect
    let syntax: RoutineSyntax
    private var outline: Outline?

    init(_ text: String, dialect: SQLDialect, syntax: RoutineSyntax) {
        self.text = text
        self.dialect = dialect
        self.syntax = syntax
        outline = Outline(text, dialect, syntax)
    }

    /// What it says; nil while it reads as no such statement.
    var header: RoutineHeader? { outline?.header }

    /// Writes what differs between the two into the text. `startingBody` gives
    /// the body one starts with: that is changed too, until the user has.
    mutating func change(from old: RoutineHeader, to new: RoutineHeader, startingBody: (RoutineHeader) -> String) {
        if new.name != old.name, let at = outline?.name {
            replace(at, with: new.name.isEmpty ? "" : dialect.identifier(new.name))
        }
        if new.arguments != old.arguments { change(arguments: old.arguments, to: new.arguments) }
        if (new.returns, new.returnsSet) != (old.returns, old.returnsSet), let outline {
            let clause = new.returns.isEmpty ? nil : "RETURNS \(new.returnsSet ? "SETOF " : "")\(new.returns)"
            write(clause, over: outline.returns, orAfter: outline.closing)
        }
        if new.language != old.language, let outline {
            write(new.language.isEmpty ? nil : "LANGUAGE \(new.language)", over: outline.language, orAfter: outline.afterType)
        }
        for (place, option) in syntax.options.enumerated() {
            let choice = new.options[place]
            guard choice != old.options[place], let outline else { continue }
            write(choice == 0 ? nil : option.choices[choice].spellings[0], over: outline.options[place], orAfter: outline.afterType)
        }
        // Only now, as what a function returns is nothing in a procedure.
        if new.kind != old.kind, let at = outline?.kind { replace(at, with: new.kind.rawValue.uppercased()) }
        let body = startingBody(new)
        if let at = outline?.body, body != startingBody(old) {
            let written = (text as NSString).substring(with: at)
            if written.trimmingCharacters(in: .whitespacesAndNewlines) == startingBody(old) {
                let isOnLines = written.hasPrefix("\n")
                replace(at, with: isOnLines ? "\n\(body)\n" : body)
            }
        }
    }

    private mutating func replace(_ range: NSRange, with new: String) {
        text = (text as NSString).replacingCharacters(in: range, with: new)
    }

    /// A clause in the place of the one there is, or on a line of its own;
    /// nil takes it out, with the space before it.
    private mutating func write(_ clause: String?, over range: NSRange?, orAfter end: Int) {
        guard let range else {
            if let clause { replace(NSRange(location: end, length: 0), with: "\n\(clause)") }
            return
        }
        if let clause { return replace(range, with: clause) }
        let all = text as NSString
        var start = range.location
        while start > 0, let unit = UnicodeScalar(all.character(at: start - 1)), CharacterSet.whitespacesAndNewlines.contains(unit) {
            start -= 1
        }
        replace(NSRange(location: start, length: NSMaxRange(range) - start), with: "")
    }

    private func written(_ argument: RoutineHeader.Argument) -> String {
        let parts = [argument.mode ?? "", argument.name.isEmpty ? "" : dialect.identifier(argument.name), argument.type]
        return (parts + (argument.defaultValue.isEmpty ? [] : ["DEFAULT", argument.defaultValue]))
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private mutating func change(arguments old: [RoutineHeader.Argument], to new: [RoutineHeader.Argument]) {
        guard let outline else { return }
        let ranges = outline.arguments
        // What is half typed in a field can read as fewer, or as more.
        if ranges.count == old.count {
            if new.count == old.count {
                for place in new.indices.reversed() where new[place] != old[place] {
                    replace(ranges[place], with: written(new[place]))
                }
                return
            }
            if let last = ranges.last, new.count == old.count + 1, Array(new.dropLast()) == old {
                // On a line of its own where the others are.
                let all = text as NSString
                let before = ranges.count > 1 ? NSMaxRange(ranges[ranges.count - 2]) : outline.inside.location
                let space = all.substring(with: NSRange(location: before, length: last.location - before))
                let line = space.lastIndex(of: "\n").map { String(space[$0...]) } ?? " "
                return replace(NSRange(location: NSMaxRange(last), length: 0), with: ",\(line)\(written(new[new.count - 1]))")
            }
            if new.count == old.count - 1, !new.isEmpty {
                let gone = new.indices.first { new[$0] != old[$0] } ?? new.count
                if Array(old[(gone + 1)...]) == Array(new[gone...]) {
                    let isLast = gone == new.count
                    let start = isLast ? NSMaxRange(ranges[gone - 1]) : ranges[gone].location
                    let end = isLast ? NSMaxRange(ranges[gone]) : ranges[gone + 1].location
                    return replace(NSRange(location: start, length: end - start), with: "")
                }
            }
        }
        replace(outline.inside, with: new.map(written).joined(separator: ", "))
    }
}

/// Where each thing is, in UTF-16 units.
private struct Outline {
    var header: RoutineHeader
    var kind: NSRange
    /// Empty, and where it would go, for a name not typed yet.
    var name: NSRange
    var arguments: [NSRange] = []
    /// Those that have a name, then the columns of `RETURNS TABLE`, which a
    /// body uses as it does arguments.
    var named: [RoutineLocal] = []
    /// Between the parentheses.
    var inside: NSRange
    /// After the closing one.
    var closing: Int
    var returns: NSRange?
    var language: NSRange?
    var options: [NSRange?]
    var body: NSRange?
    /// Also where the body is still to be closed.
    var bodyStart: Int?

    /// After what it returns, or else the arguments.
    var afterType: Int { returns.map { NSMaxRange($0) } ?? closing }

    init?(_ text: String, _ dialect: SQLDialect, _ syntax: RoutineSyntax) {
        let all = text as NSString
        let pieces = Piece.pieces(of: text, dialect)
        guard pieces.first?.word == "CREATE",
            let kindPlace = pieces.firstIndex(where: { $0.word == "FUNCTION" || $0.word == "PROCEDURE" }),
            let opening = pieces[kindPlace...].firstIndex(where: { $0.symbol == "(" })
        else { return nil }
        kind = pieces[kindPlace].range
        let isFunction = pieces[kindPlace].word == "FUNCTION"

        // The name, after a schema and a dot where it has one.
        var names = pieces[(kindPlace + 1)..<opening]
        if names.prefix(3).map(\.word) == ["IF", "NOT", "EXISTS"] { names = names.dropFirst(3) }
        guard names.allSatisfy({ $0.isName || $0.symbol == "." }) else { return nil }
        var plain = ""
        if let last = names.last, last.isName {
            guard names.count == 1 || names.dropLast().last?.symbol == "." else { return nil }
            name = last.range
            plain = dialect.plainName(all.substring(with: last.range), isQuoted: last.kind == .quoted)
        } else {
            let end = NSMaxRange(pieces[opening - 1].range)
            name = NSRange(location: names.isEmpty ? pieces[opening].range.location : end, length: 0)
        }
        header = RoutineHeader(kind: isFunction ? .function : .procedure, name: plain)

        // The arguments, between commas that are in no other parentheses.
        guard let (parts, close) = Self.parts(of: pieces, from: opening) else { return nil }
        let insideStart = NSMaxRange(pieces[opening].range)
        inside = NSRange(location: insideStart, length: pieces[close].range.location - insideStart)
        closing = NSMaxRange(pieces[close].range)
        let modes = syntax.modes(of: header.kind)
        for part in parts {
            let own = pieces[part]
            arguments.append(
                own.isEmpty ? NSRange(location: NSMaxRange(pieces[part.lowerBound - 1].range), length: 0) : own.span)
            let (argument, name) = Self.argument(own, all, dialect, syntax, modes)
            header.arguments.append(argument)
            if let name { named.append(RoutineLocal(.argument, name, type: argument.type, in: all, dialect)) }
        }

        // What follows, outside of any parentheses, up to the body.
        var rest: [Int] = []
        var depth = 0
        var end = pieces.count
        for place in (close + 1)..<max(close + 1, pieces.count) {
            let piece = pieces[place]
            // The type `SET('a', 'b')` and `CHARACTER SET` start no body.
            let isInType = ["RETURNS", "CHARACTER"].contains(pieces[place - 1].word)
            if depth == 0, piece.symbol == ";" || (!isInType && piece.word.map(syntax.bodyStarts.contains) == true) {
                end = place
                break
            }
            if piece.symbol == ")" || piece.symbol == "]" { depth -= 1 }
            if depth == 0 { rest.append(place) }
            if piece.symbol == "(" || piece.symbol == "[" { depth += 1 }
        }
        func word(_ place: Int) -> String? { rest.indices.contains(place) ? pieces[rest[place]].word : nil }

        header.options = syntax.options.map { _ in 0 }
        options = syntax.options.map { _ in nil }
        for (place, option) in syntax.options.enumerated() {
            // The longest first: `NOT DETERMINISTIC` holds the other.
            let spellings = option.choices.enumerated()
                .flatMap { choice in choice.element.spellings.map { (choice.offset, $0.split(separator: " ").map(String.init)) } }
                .sorted { $0.1.count > $1.1.count }
            search: for at in rest.indices {
                for (choice, words) in spellings where words.indices.allSatisfy({ word(at + $0) == words[$0] }) {
                    header.options[place] = choice
                    options[place] = NSUnionRange(pieces[rest[at]].range, pieces[rest[at + words.count - 1]].range)
                    break search
                }
            }
        }

        // `RETURNS NULL ON NULL INPUT` names no type.
        if isFunction, let at = rest.indices.first(where: { word($0) == "RETURNS" && word($0 + 1) != "NULL" }) {
            let next = rest[(at + 1)...].first {
                pieces[$0].kind == .string || pieces[$0].word.map(syntax.clauseStarts.contains) == true
            }
            let returned = pieces[(rest[at] + 1)..<(next ?? end)]
            returns = pieces[rest[at]..<(rest[at] + 1 + returned.count)].span
            header.returnsSet = syntax.returnsSets && returned.first?.word == "SETOF"
            header.returns = all.text(of: header.returnsSet ? returned.dropFirst() : returned)
            let opening = returned.startIndex + 1
            if returned.first?.word == "TABLE", returned.indices.contains(opening), pieces[opening].symbol == "(",
                let columns = Self.parts(of: pieces, from: opening)?.parts
            {
                for column in columns {
                    guard let name = pieces[column].first, name.isName else { continue }
                    named.append(RoutineLocal(.argument, name, type: all.text(of: pieces[column].dropFirst()), in: all, dialect))
                }
            }
        }
        if !syntax.languages.isEmpty, let at = rest.indices.first(where: { word($0) == "LANGUAGE" }), at + 1 < rest.count {
            let named = pieces[rest[at + 1]]
            language = NSUnionRange(pieces[rest[at]].range, named.range)
            header.language = all.substring(with: named.range).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        }

        if let at = rest.indices.first(where: { word($0) == "AS" }), at + 1 < rest.count, pieces[rest[at + 1]].kind == .string {
            let string = pieces[rest[at + 1]].range
            let written = all.substring(with: string)
            if written.hasPrefix("$"), let tagEnd = written.dropFirst().firstIndex(of: "$") {
                let tag = String(written[...tagEnd])
                let size = tag.utf16.count
                bodyStart = string.location + size
                if string.length >= 2 * size, written.hasSuffix(tag) {
                    body = NSRange(location: string.location + size, length: string.length - 2 * size)
                }
            }
        } else if end < pieces.count, pieces[end].symbol != ";" {
            let from = pieces[end].range.location
            bodyStart = from
            body = NSRange(location: from, length: all.substring(from: from).withoutLastSemicolon.utf16.count)
        }
    }

    /// What is between the commas in the parentheses that open at `opening`,
    /// but in no others, and where they close.
    private static func parts(of pieces: [Piece], from opening: Int) -> (parts: [Range<Int>], close: Int)? {
        var depth = 0
        var parts: [Range<Int>] = []
        var start = opening + 1
        for place in opening..<pieces.count {
            switch pieces[place].symbol {
            case "(", "[": depth += 1
            case ")", "]": depth -= 1
            case "," where depth == 1:
                parts.append(start..<place)
                start = place + 1
            default: break
            }
            guard depth == 0 else { continue }
            if !parts.isEmpty || start < place { parts.append(start..<place) }
            return (parts, place)
        }
        return nil
    }

    private static func argument(
        _ pieces: ArraySlice<Piece>, _ all: NSString, _ dialect: SQLDialect, _ syntax: RoutineSyntax, _ modes: [String]
    ) -> (RoutineHeader.Argument, name: Piece?) {
        var pieces = pieces
        var name: Piece?
        var argument = RoutineHeader.Argument(name: "", type: "")
        if pieces.count > 1, let word = pieces.first?.word, modes.contains(word) {
            pieces.removeFirst()
            argument.mode = word
            if word == "IN", pieces.count > 1, pieces.first?.word == "OUT", modes.contains("INOUT") {
                pieces.removeFirst()
                argument.mode = "INOUT"
            }
        }
        if syntax.hasDefaults, let at = pieces.firstIndex(where: { $0.word == "DEFAULT" || $0.symbol == "=" }) {
            argument.defaultValue = all.text(of: pieces[(at + 1)...])
            pieces = pieces[..<at]
        }
        if let first = pieces.first, first.isName, !syntax.argumentNamesAreOptional || hasName(pieces) {
            argument.name = dialect.plainName(all.substring(with: first.range), isQuoted: first.kind == .quoted)
            name = first
            pieces.removeFirst()
        }
        argument.type = all.text(of: pieces)
        return (argument, name)
    }

    /// The types of several words, by the first: what can come after it.
    private static let longTypes: [String: Set<String>] = [
        "DOUBLE": ["PRECISION"], "CHARACTER": ["VARYING"], "CHAR": ["VARYING"], "NCHAR": ["VARYING"], "BIT": ["VARYING"],
        "NATIONAL": ["CHARACTER", "CHAR"], "TIMESTAMP": ["WITH", "WITHOUT"], "TIME": ["WITH", "WITHOUT"],
        "INTERVAL": ["YEAR", "MONTH", "DAY", "HOUR", "MINUTE", "SECOND"],
    ]

    /// Whether the first of these is a name, and not where a type starts.
    private static func hasName(_ pieces: ArraySlice<Piece>) -> Bool {
        guard let second = pieces.dropFirst().first, second.isName else { return false }
        guard let first = pieces.first?.word, let next = second.word else { return true }
        return longTypes[first]?.contains(next) != true
    }
}

/// A name that only the body of a function, a procedure or a trigger knows.
struct RoutineLocal: Equatable {
    enum Kind: String {
        case argument, variable
    }

    var kind: Kind
    /// As the database has it.
    var name: String
    /// As it is declared, in its quotes if it has any.
    var written: String
    var isQuoted: Bool
    var type: String

    /// What a list shows.
    var title: String { isQuoted ? name : written }

    fileprivate init(_ kind: Kind, _ name: Piece, type: String, in all: NSString, _ dialect: SQLDialect) {
        self.kind = kind
        written = all.substring(with: name.range)
        isQuoted = name.kind == .quoted
        self.name = dialect.plainName(written, isQuoted: isQuoted)
        self.type = type.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The arguments, then the variables declared before the cursor in the
    /// blocks it is in. Nil when it is in no body.
    static func known(at cursor: Int, in text: String, dialect: SQLDialect, syntax: RoutineSyntax) -> [RoutineLocal]? {
        var found: [RoutineLocal] = []
        var start = 0
        if let outline = Outline(text, dialect, syntax) {
            guard let bodyStart = outline.bodyStart, cursor >= bodyStart, cursor <= outline.body.map({ NSMaxRange($0) }) ?? cursor
            else { return nil }
            start = bodyStart
            found = outline.named
        } else if syntax.declaresInSections {
            // There only a function has a body, not a trigger.
            return nil
        }
        let before = (text as NSString).substring(with: NSRange(location: start, length: cursor - start))
        found += declared(in: before, dialect, inSections: syntax.declaresInSections)
        // One of an inner block hides the others of its name.
        var seen: Set<String> = []
        return found.reversed().filter { seen.insert($0.name.lowercased()).inserted }.reversed()
    }

    private static func declared(in body: String, _ dialect: SQLDialect, inSections: Bool) -> [RoutineLocal] {
        let all = body as NSString
        let pieces = Piece.pieces(of: body, dialect)
        var blocks: [[RoutineLocal]] = [[]]
        /// In a section, whose block has yet to begin.
        var isDeclaring = false
        var place = 0
        /// Reads the declaration from `start`, unless it is still being typed.
        func declare(from start: Int) -> Bool {
            guard let end = pieces[start...].firstIndex(where: { $0.symbol == ";" || (inSections && $0.word == "BEGIN") }) else {
                return false
            }
            blocks[blocks.count - 1] += variables(pieces[start..<end], all, dialect)
            place = pieces[end].symbol == ";" ? end + 1 : end
            return true
        }
        while place < pieces.count {
            let word = pieces[place].word
            let next = place + 1 < pieces.count ? pieces[place + 1].word : nil
            if isDeclaring, word != "BEGIN", word != "DECLARE" {
                guard declare(from: place) else { break }
                continue
            }
            switch word {
            case "DECLARE" where inSections:
                if !isDeclaring { blocks.append([]) }
                isDeclaring = true
            case "DECLARE":
                // A handler has statements in it, and no name.
                let isHandler = place + 2 < pieces.count && pieces[place + 2].word == "HANDLER"
                if !isHandler {
                    guard declare(from: place + 1) else { return blocks.flatMap { $0 } }
                    continue
                }
            case "BEGIN":
                if !isDeclaring { blocks.append([]) }
                isDeclaring = false
            case "CASE" where place == 0 || pieces[place - 1].word != "END":
                blocks.append([])
            case "END" where !["IF", "LOOP", "WHILE", "REPEAT"].contains(next):
                if blocks.count > 1 { blocks.removeLast() }
            default:
                break
            }
            place += 1
        }
        return blocks.flatMap { $0 }
    }

    /// What one declaration names: `a, b INT DEFAULT 0` or `a CONSTANT integer := 0`.
    private static func variables(_ pieces: ArraySlice<Piece>, _ all: NSString, _ dialect: SQLDialect) -> [RoutineLocal] {
        guard let first = pieces.first, first.isName else { return [] }
        var names = [first]
        var rest = pieces.dropFirst()
        while rest.first?.symbol == ",", let next = rest.dropFirst().first, next.isName {
            names.append(next)
            rest = rest.dropFirst(2)
        }
        if rest.first?.word == "CONSTANT" { rest.removeFirst() }
        // An error by another name, and no value.
        if rest.first?.word == "CONDITION" { return [] }
        let end = rest.firstIndex {
            ["DEFAULT", "NOT", "COLLATE"].contains($0.word) || $0.symbol == ":" || $0.symbol == "="
        }
        let isCursor = ["CURSOR", "SCROLL"].contains(rest.first?.word) || rest.prefix(2).map(\.word) == ["NO", "SCROLL"]
        let type = isCursor ? "cursor" : all.text(of: rest[..<(end ?? rest.endIndex)])
        return names.map { RoutineLocal(.variable, $0, type: type, in: all, dialect) }
    }
}

/// A word, a name, a string or a sign. Comments and space are none.
private struct Piece {
    enum Kind: Equatable {
        /// In upper case.
        case word(String)
        case quoted
        case string
        case symbol(Character)
        case other
    }
    let kind: Kind
    let range: NSRange

    var word: String? { if case .word(let word) = kind { word } else { nil } }
    var symbol: Character? { if case .symbol(let symbol) = kind { symbol } else { nil } }
    var isName: Bool { word != nil || kind == .quoted }

    static func pieces(of text: String, _ dialect: SQLDialect) -> [Piece] {
        let units = Array(text.utf16)
        var whole = SQLTokenizer.tokens(in: text, dialect: dialect).filter { $0.kind != .keyword && $0.kind != .typeName }[...]
        var pieces: [Piece] = []
        var index = 0
        func isWord(_ unit: UInt16) -> Bool {
            // What is not ASCII is a letter, as the servers have it.
            guard unit < 128, let scalar = UnicodeScalar(unit) else { return true }
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "$"
        }
        while index < units.count {
            if let token = whole.first, token.range.location == index {
                whole.removeFirst()
                index = max(index + 1, NSMaxRange(token.range))
                switch token.kind {
                case .comment: break
                case .string: pieces.append(Piece(kind: .string, range: token.range))
                case .quotedIdentifier: pieces.append(Piece(kind: .quoted, range: token.range))
                default: pieces.append(Piece(kind: .other, range: token.range))
                }
                continue
            }
            let start = index
            index += 1
            if isWord(units[start]) {
                while index < units.count, isWord(units[index]), whole.first?.range.location != index { index += 1 }
                let word = String(decoding: units[start..<index], as: UTF16.self).uppercased()
                pieces.append(Piece(kind: .word(word), range: NSRange(location: start, length: index - start)))
            } else if let scalar = UnicodeScalar(units[start]), !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                pieces.append(Piece(kind: .symbol(Character(scalar)), range: NSRange(location: start, length: 1)))
            }
        }
        return pieces
    }
}

extension Collection where Element == Piece {
    /// From the first to the last; an empty one at 0 for none.
    fileprivate var span: NSRange {
        guard let first else { return NSRange(location: 0, length: 0) }
        return reduce(first.range) { NSUnionRange($0, $1.range) }
    }
}

extension NSString {
    fileprivate func text(of pieces: ArraySlice<Piece>) -> String { substring(with: pieces.span) }
}
