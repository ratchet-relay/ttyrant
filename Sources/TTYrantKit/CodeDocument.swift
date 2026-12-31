import Foundation

/// Reads a language a line at a time, as a grammar does.
public protocol LineSyntax {
    /// What a line leaves open for the next one, such as a comment.
    associatedtype State: Equatable
    /// The tokens are in UTF-16 units of the line, which comes without its
    /// line break. The first line has no state before it.
    func read(_ line: String, after state: State?) -> (tokens: [CodeToken], end: State)
}

/// Reads a whole text at once, for a language where what a line is can
/// depend on what comes after it.
public protocol TextSyntax {
    /// In UTF-16 units of the text. A token lies over those before it.
    func read(_ text: String) -> [CodeToken]
}

public enum CodeSyntax {
    case byLine(any LineSyntax)
    case byText(any TextSyntax)
}

/// What a place in a text is, by its tokens: a string, a comment and a name
/// in quotes are text, anything else is code.
public enum CodePlace: Equatable, Sendable {
    case code, text
    /// Its line is still to be read.
    case unknown
}

/// Where the code of a line ends, before a place in it.
public enum CodeEnd: Equatable, Sendable {
    /// The last unit that is no space and not in a comment.
    case at(Int)
    /// There is none.
    case nothing
    /// Its line is still to be read.
    case unknown
}

/// A part of the code of a text, as `CodeDocument.codeAbove` gives it.
public struct CodePart: Equatable, Sendable {
    public var range: NSRange
    /// In lower case, and with nothing in it when it is longer than was asked for.
    public var word: String?
    public var isKeyword = false
    /// What it is when it is neither a word nor text.
    public var unit: UnicodeScalar?
    /// Whether it is a string or a name in quotes, or a piece of one: one
    /// has several where it goes over lines, or another token lies over it.
    public var isText = false
}

/// A text being edited, by line, with the tokens of each. After an edit only
/// what it may have changed is read again, and `update` says which lines are
/// to be colored again.
public final class CodeDocument {
    private struct Line {
        /// In UTF-16 units of the text.
        var start: Int
        var tokens: [CodeToken] = []
        /// The state the line after it was read with, if that was read.
        var end: (any Equatable)?
        /// Whether its tokens are to be read again.
        var isStale = true
        /// Whether its text was edited since it was last given out.
        var isEdited = true
    }

    private var units: [UInt16]
    private var lines: [Line] = []
    /// No line before it is stale.
    private var firstStale = 0
    /// Goes up with every edit.
    public private(set) var version = 0

    /// Another one reads the whole text again.
    public var syntax: CodeSyntax? {
        didSet {
            for line in lines.indices {
                lines[line].isStale = true
                lines[line].end = nil
            }
            firstStale = 0
        }
    }

    public init(_ text: String = "", syntax: CodeSyntax? = nil) {
        units = Array(text.utf16)
        self.syntax = syntax
        lines = starts(in: 0..<units.count).map { Line(start: $0) }
    }

    // MARK: The text

    public var text: String { text(0..<units.count) }

    // Much faster than decoding them as UTF-16, which a key waits for.
    private func text(_ range: Range<Int>) -> String {
        units[range].withUnsafeBufferPointer { part in
            part.baseAddress.map { String(utf16CodeUnits: $0, count: part.count) } ?? ""
        }
    }

    /// At least one: a text with nothing in it has an empty line.
    public var count: Int { lines.count }

    /// The line that `location` is in.
    public func line(at location: Int) -> Int {
        var (low, high) = (0, lines.count)
        while high - low > 1 {
            let middle = (low + high) / 2
            if lines[middle].start <= location { low = middle } else { high = middle }
        }
        return low
    }

    /// Where a line is, without its line break.
    public func range(of line: Int) -> NSRange {
        let start = lines[line].start
        guard line + 1 < lines.count else { return NSRange(location: start, length: units.count - start) }
        var end = lines[line + 1].start - 1
        if end > start, units[end] == 10, units[end - 1] == 13 { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    public func text(of line: Int) -> String {
        let range = range(of: line)
        return text(range.location..<NSMaxRange(range))
    }

    /// In UTF-16 units of the line, as last read.
    public func tokens(of line: Int) -> [CodeToken] { lines[line].tokens }

    /// Where the lines start in a part of the text that starts with one, with
    /// the one right after the part if a line break ends it.
    private func starts(in part: Range<Int>) -> [Int] {
        var found = [part.lowerBound]
        for at in part {
            switch units[at] {
            case 10, 0x85, 0x2028, 0x2029: found.append(at + 1)
            case 13 where at + 1 == units.count || units[at + 1] != 10: found.append(at + 1)
            default: break
            }
        }
        return found
    }

    // MARK: Editing

    /// Puts `text` in place of `range`, which is in UTF-16 units.
    public func edit(_ range: NSRange, with text: String) {
        version += 1
        var first = line(at: range.location)
        // A `\r` that ended the line above may now be one break with a `\n`.
        if first > 0, range.location == lines[first].start, units[range.location - 1] == 13 { first -= 1 }
        let last = line(at: NSMaxRange(range))
        let before = units.count
        units.replaceSubrange(range.location..<NSMaxRange(range), with: text.utf16)
        let change = units.count - before
        let isFollowed = last + 1 < lines.count
        let end = isFollowed ? lines[last + 1].start + change : units.count
        var made = starts(in: lines[first].start..<end).map { Line(start: $0) }
        // That one is there already.
        if isFollowed { made.removeLast() }
        // The line after was read with this state, and is right for as long
        // as reading comes to the same one.
        made[made.count - 1].end = lines[last].end
        if change != 0 {
            for line in lines.indices[(last + 1)...] { lines[line].start += change }
        }
        lines.replaceSubrange(first...last, with: made)
        firstStale = min(firstStale, first)
    }

    // MARK: Reading

    /// Whether everything was read since the last edit.
    public var isUpToDate: Bool { nextStale() == nil }

    private func nextStale() -> Int? {
        lines[min(firstStale, lines.count)...].firstIndex { $0.isStale }
    }

    /// Reads what is out of date, and stops once `budget` is over; the rest is
    /// for the next call. A syntax that reads the whole text always does so.
    /// Gives the lines to color again: those whose tokens are others now, and
    /// those that were edited.
    public func update(within budget: Duration) -> IndexSet {
        guard !isUpToDate else { return [] }
        switch syntax {
        case .byLine(let syntax): return read(by: syntax, within: budget)
        case .byText(let syntax): return take(syntax.read(text))
        case nil: return take([])
        }
    }

    private func read<Syntax: LineSyntax>(by syntax: Syntax, within budget: Duration) -> IndexSet {
        var changed = IndexSet()
        let clock = ContinuousClock()
        let end = clock.now + budget
        while let line = nextStale() {
            let read = syntax.read(text(of: line), after: line > 0 ? lines[line - 1].end as? Syntax.State : nil)
            if set(read.tokens, of: line) { changed.insert(line) }
            if line + 1 < lines.count, lines[line].end as? Syntax.State != read.end { lines[line + 1].isStale = true }
            lines[line].end = read.end
            firstStale = line + 1
            if clock.now >= end { break }
        }
        return changed
    }

    /// Takes the tokens of the whole text.
    private func take(_ tokens: [CodeToken]) -> IndexSet {
        var fresh = [[CodeToken]](repeating: [], count: lines.count)
        var line = 0
        for token in tokens {
            // Mostly the line of the one before, or one soon after.
            if token.range.location < lines[line].start { line = self.line(at: token.range.location) }
            while line + 1 < lines.count, lines[line + 1].start <= token.range.location { line += 1 }
            // One may go on over several lines.
            var part = line
            while part < lines.count, lines[part].start < NSMaxRange(token.range) {
                let within = NSIntersectionRange(token.range, range(of: part))
                if within.length > 0 {
                    let range = NSRange(location: within.location - lines[part].start, length: within.length)
                    fresh[part].append(CodeToken(kind: token.kind, range: range))
                }
                part += 1
            }
        }
        var changed = IndexSet()
        for line in lines.indices where set(fresh[line], of: line) { changed.insert(line) }
        firstStale = lines.count
        return changed
    }

    /// Whether the line is to be colored again.
    private func set(_ tokens: [CodeToken], of line: Int) -> Bool {
        let isChanged = lines[line].isEdited || lines[line].tokens != tokens
        if isChanged { lines[line].tokens = tokens }
        lines[line].isEdited = false
        lines[line].isStale = false
        return isChanged
    }

    // MARK: Code or text

    private static func isText(_ kind: CodeToken.Kind) -> Bool {
        kind == .string || kind == .comment || kind == .quotedName
    }

    private static func place(_ tokens: [CodeToken], at offset: Int) -> CodePlace {
        tokens.last { NSLocationInRange(offset, $0.range) }.map { isText($0.kind) ? .text : .code } ?? .code
    }

    /// Whether every line up to `line` was read since the last edit.
    private func isRead(through line: Int) -> Bool {
        nextStale().map { $0 > line } ?? true
    }

    /// What the unit at `location` is, by the token that lies over the
    /// others there. Nothing is read for it.
    public func place(at location: Int) -> CodePlace {
        let line = line(at: location)
        guard isRead(through: line) else { return .unknown }
        return Self.place(lines[line].tokens, at: location - lines[line].start)
    }

    /// What `typed` would be if it were written at `location`, without
    /// writing it: the end of a token cannot say, and a `$` may only become
    /// code with the `(` after it. It has no line break. A syntax that reads
    /// by line reads the one line, and one that reads the whole text reads
    /// all of it once. What starts a name in quotes there, as `[` does in T-SQL, is code: only the rest of the name is text.
    public func place(of typed: String, at location: Int) -> CodePlace {
        switch syntax {
        case .byLine(let syntax): return place(of: typed, at: location, by: syntax)
        case .byText(let syntax):
            var all = units
            all.insert(contentsOf: typed.utf16, at: location)
            let text = all.withUnsafeBufferPointer { part in
                part.baseAddress.map { String(utf16CodeUnits: $0, count: part.count) } ?? ""
            }
            let tokens = syntax.read(text)
            if tokens.contains(where: { $0.kind == .quotedName && $0.range.location == location }) { return .code }
            return Self.place(tokens, at: location)
        case nil: return .code
        }
    }

    private func place<Syntax: LineSyntax>(of typed: String, at location: Int, by syntax: Syntax) -> CodePlace {
        let line = line(at: location)
        var before: Syntax.State?
        if line > 0 {
            // The line itself may be stale: only what it starts with counts.
            guard isRead(through: line - 1), let state = lines[line - 1].end as? Syntax.State else { return .unknown }
            before = state
        }
        let range = range(of: line)
        var part = Array(units[range.location..<NSMaxRange(range)])
        part.insert(contentsOf: typed.utf16, at: location - range.location)
        let text = part.withUnsafeBufferPointer { part in
            part.baseAddress.map { String(utf16CodeUnits: $0, count: part.count) } ?? ""
        }
        return Self.place(syntax.read(text, after: before).tokens, at: location - range.location)
    }

    /// Whether a string, a comment or a name in quotes holds the unit at
    /// `location` and not the one at `other`: a bracket in there does not
    /// close one outside of it. One that goes on over several lines only
    /// counts as holding both in one line. Nil when the line is still to be read.
    public func isInText(at location: Int, apartFrom other: Int) -> Bool? {
        let line = line(at: location)
        guard isRead(through: line) else { return nil }
        let start = lines[line].start
        let isOneLine = self.line(at: other) == line
        return lines[line].tokens.contains { token in
            Self.isText(token.kind) && NSLocationInRange(location - start, token.range)
                && !(isOneLine && NSLocationInRange(other - start, token.range))
        }
    }

    /// Whether the unit at `location` is the last of a string, a comment or
    /// a name in quotes that the unit before it is in too: a quote that
    /// ends one, and not one that starts it. Nil when the line is still to
    /// be read.
    public func endsText(at location: Int) -> Bool? {
        let line = line(at: location)
        guard isRead(through: line) else { return nil }
        let offset = location - lines[line].start
        return lines[line].tokens.contains { token in
            Self.isText(token.kind) && NSMaxRange(token.range) == offset + 1 && token.range.location < offset
        }
    }

    /// Whether the unit at `location` is of a keyword, by the token that
    /// lies over the others there. Nil when the line is still to be read.
    public func isKeyword(at location: Int) -> Bool? {
        let line = line(at: location)
        guard isRead(through: line) else { return nil }
        let offset = location - lines[line].start
        return lines[line].tokens.last { NSLocationInRange(offset, $0.range) }?.kind == .keyword
    }

    /// Gives the code in the lines above the one `location` is in, a part at
    /// a time from the last back, for as long as `next` asks for more. A
    /// word is a part, and so is each other unit. Spaces and comments are
    /// passed over, and what is in a string or a name in quotes is not told.
    /// Nothing is read for it: with a line still to be read there is none.
    public func codeAbove(_ location: Int, longest: Int, next: (CodePart) -> Bool) {
        func isOfWord(_ unit: UInt16) -> Bool {
            switch unit {
            case 48...57, 65...90, 95, 97...122, 128...: true
            default: false
            }
        }
        var line = line(at: location) - 1
        guard line >= 0, isRead(through: line) else { return }
        // The token over each unit of a line, so that a long line is gone through once.
        var over: [Int] = []
        while line >= 0 {
            let range = range(of: line)
            let (start, tokens) = (range.location, lines[line].tokens)
            over.removeAll(keepingCapacity: true)
            over.append(contentsOf: repeatElement(-1, count: range.length))
            for (index, token) in tokens.enumerated() {
                let within = NSIntersectionRange(token.range, NSRange(location: 0, length: range.length))
                for at in within.location..<NSMaxRange(within) { over[at] = index }
            }
            var end = range.length
            while end > 0 {
                let token = over[end - 1]
                let kind = token < 0 ? nil : tokens[token].kind
                var first = end - 1
                if let kind, Self.isText(kind) {
                    while first > 0, over[first - 1] == token { first -= 1 }
                    let part = CodePart(range: NSRange(location: start + first, length: end - first), isText: true)
                    if kind != .comment, !next(part) { return }
                } else if isOfWord(units[start + first]) {
                    while first > 0, isOfWord(units[start + first - 1]) { first -= 1 }
                    let word = NSRange(location: start + first, length: end - first)
                    let isKeyword = over[first] >= 0 && tokens[over[first]].kind == .keyword
                    let text = word.length <= longest ? text(word.location..<NSMaxRange(word)).lowercased() : ""
                    if !next(CodePart(range: word, word: text, isKeyword: isKeyword)) { return }
                } else if units[start + first] != 32, units[start + first] != 9 {
                    let part = CodePart(range: NSRange(location: start + first, length: 1), unit: UnicodeScalar(units[start + first]))
                    if !next(part) { return }
                }
                end = first
            }
            line -= 1
        }
    }

    /// The last unit of code before `location` in its line: spaces, tabs and
    /// comments are passed over. A string is not, as it is no end of a
    /// line's code to leave out. Nothing is read for it.
    public func lastCode(before location: Int) -> CodeEnd {
        let line = line(at: location)
        guard isRead(through: line) else { return .unknown }
        let start = lines[line].start
        var at = min(location, NSMaxRange(range(of: line)))
        while at > start {
            let unit = units[at - 1]
            let isComment = lines[line].tokens.last { NSLocationInRange(at - 1 - start, $0.range) }?.kind == .comment
            if unit != 32, unit != 9, !isComment { return .at(at - 1) }
            at -= 1
        }
        return .nothing
    }
}
