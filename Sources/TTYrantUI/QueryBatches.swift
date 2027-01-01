import DatabaseDriver
import Foundation

// What can be run by itself of a script that goes to the server in batches. T-SQL needs no semicolon between two
// statements, so where one ends is known only by what is around it.

extension QueryText {
    struct BatchStatement: Equatable {
        /// In UTF-16 units of the text, with the semicolon that ends it.
        var range: Range<Int>
        /// Where the space and the comments before it start.
        var start: Int
        /// Whether it is one statement, all of it, that does the same without the rest of its batch.
        var isClear: Bool
    }

    /// The pieces of each batch that semicolons end: not those in a `BEGIN ... END`. A batch that makes a routine or a
    /// view is one piece.
    static func batchStatements(in text: String, dialect: SQLDialect) -> [BatchStatement] {
        let units = Array(text.utf16)
        let tokens = SQLTokenizer.tokens(in: units, dialect: dialect)
        let bare = bareUnits(units, tokens)
        var found: [BatchStatement] = []
        func add(_ batch: Range<Int>) {
            var pieces: [BatchStatement] = []
            var isAfterModule = false
            for piece in self.pieces(of: bare, in: batch, dialect: dialect) {
                func isCode(_ unit: UInt16) -> Bool { unit != 0x3B && !(UnicodeScalar(unit).map(Character.init)?.isWhitespace ?? false) }
                guard let first = bare[piece].firstIndex(where: isCode), let last = bare[piece].lastIndex(where: { isCode($0) || $0 == 0x3B }) else { continue }
                let words = outerWords(of: bare[piece])
                if makesModule(words) {
                    if pieces.isEmpty {
                        let end = bare[batch].lastIndex { isCode($0) || $0 == 0x3B } ?? last
                        return found.append(BatchStatement(range: first..<end + 1, start: piece.lowerBound, isClear: true))
                    }
                }
                // The server takes one only at the start of its batch, and all that follows is its code. No semicolon need be before it.
                if words.indices.contains(where: { makesModule(words[$0...]) }) { isAfterModule = true }
                let continues = words.first == "else" || (words.first == "end" && words.dropFirst().first != "conversation")
                pieces.append(BatchStatement(
                    range: first..<last + 1, start: piece.lowerBound,
                    isClear: !isAfterModule && !continues && isPlainlyOne(words, endsInSemicolon: bare[last] == 0x3B)))
            }
            if pieces.count > 1 {
                for index in pieces.indices where pieces[index].isClear && usesVariable(bare[pieces[index].range]) { pieces[index].isClear = false }
            }
            found += pieces
        }
        var start = 0
        for separator in SQLScript.separators(in: units, tokens: tokens, dialect: dialect) {
            add(start..<separator.line.lowerBound)
            start = separator.line.upperBound
        }
        add(start..<units.count)
        return found
    }

    /// Splits a batch after each semicolon that is in no block.
    private static func pieces(of bare: [UInt16], in batch: Range<Int>, dialect: SQLDialect) -> [Range<Int>] {
        let text = String(decoding: bare[batch], as: UTF16.self)
        let parts = wordOrMark.matches(in: text, range: NSRange(location: 0, length: batch.count)).map { match in
            (word: (text as NSString).substring(with: match.range).lowercased(), end: batch.lowerBound + NSMaxRange(match.range))
        }
        var pieces: [Range<Int>] = []
        var (start, depth) = (batch.lowerBound, 0)
        for (index, part) in parts.enumerated() {
            let next = index + 1 < parts.count ? parts[index + 1].word : ""
            switch part.word {
            case "begin" where dialect.statementsWithBegin?.contains(next) != true: depth += 1
            case "case": depth += 1
            case "end" where next != "conversation" && !SQLScript.isColumnEnd(after: parts[max(index - 3, 0)..<index].map(\.word)): depth = max(0, depth - 1)
            case ";" where depth == 0:
                pieces.append(start..<part.end)
                start = part.end
            default: break
            }
        }
        return pieces + [start..<batch.upperBound]
    }

    /// A number, a word, or any other mark. A word can follow a number at once.
    private static let wordOrMark = try! NSRegularExpression(pattern: SQLDialect.transactNumber + #"|[\w@#$]+|[^\w\s]"#)

    /// Whether a statement uses a variable that it does not declare itself. `@name =` in a call is the name of an argument.
    private static func usesVariable(_ bare: ArraySlice<UInt16>) -> Bool {
        let text = String(decoding: bare, as: UTF16.self)
        let parts = wordOrMark.matches(in: text, range: NSRange(location: 0, length: bare.count))
            .map { (text as NSString).substring(with: $0.range).lowercased() }
        guard let first = parts.first else { return false }
        let isCall = ["exec", "execute"].contains(first) || !(starting.contains(first) || first == "with")
        var depth = 0
        var declared: Set<String> = []
        for (index, part) in parts.enumerated() {
            if part == "(" { depth += 1 }
            if part == ")" { depth -= 1 }
            guard part.hasPrefix("@"), !part.hasPrefix("@@"), !declared.contains(part) else { continue }
            let before = index > 0 ? parts[index - 1] : ""
            if first == "declare", depth == 0, before == "declare" || before == "," {
                declared.insert(part)
                continue
            }
            // `exec @result = p` sets a variable.
            if isCall, depth == 0, !["exec", "execute"].contains(before), index + 1 < parts.count, parts[index + 1] == "=" { continue }
            return true
        }
        return false
    }

    /// Whether they make a routine or a view, which is then all its batch does.
    private static func makesModule(_ words: some Collection<String>) -> Bool {
        guard let first = words.first, first == "create" || first == "alter" else { return false }
        return words.dropFirst().first { $0 != "or" && $0 != "alter" }.map(["procedure", "proc", "function", "trigger", "view"].contains) ?? false
    }

    /// Where the query is that an INSERT takes its rows from, as an index in `words`. Nil when it takes them from something
    /// else, `values (1)` or `(select 1)`: a SELECT after that is another statement.
    private static func querySource(ofInsertAt insert: Int, in words: [String]) -> Int? {
        guard let select = words[insert...].firstIndex(of: "select") else { return nil }
        let isOther = words[insert..<select].contains { word in
            ["values", "default"].contains(word) || (word.hasPrefix("(") && word.split { " (".contains($0) }.contains("select"))
        }
        return isOther ? nil : select
    }

    /// Words that can start a statement.
    static let starting: Set = [
        "alter", "backup", "begin", "break", "bulk", "checkpoint", "close", "commit", "continue", "copy", "create", "dbcc", "deallocate",
        "declare", "delete", "deny", "disable", "drop", "enable", "exec", "execute", "fetch", "get", "goto", "grant", "if", "insert", "kill",
        "merge", "move", "open", "print", "raiserror", "readtext", "receive", "reconfigure", "rename", "restore", "return", "revert", "revoke",
        "rollback", "save", "select", "send", "set", "setuser", "shutdown", "throw", "truncate", "update", "updatetext", "use", "waitfor",
        "while", "writetext",
    ]

    /// Each word outside of parentheses in lower case, and what is in a pair of them as one, `(5)`.
    /// None is from a comment, and one from a string or a quoted name has nothing of its text.
    static func outerWords(in sql: String, _ dialect: SQLDialect) -> [String] { outerWords(of: bareUnits(sql, dialect)[...]) }

    /// A name has its dots with it, `t.enable`, but `select.5` is two words. Made once: a script can have
    /// tens of thousands of statements, and making it takes longer than reading one.
    private static let outerWord = try! NSRegularExpression(
        pattern: SQLDialect.transactNumber + #"|\.*[\p{L}_@#$][\w@#$]*(?:\.+[\p{L}_@#$][\w@#$]*)*|[\w@#$]+|\x{2}+|[()]"#)

    private static func outerWords(of units: ArraySlice<UInt16>) -> [String] {
        let bare = String(decoding: units, as: UTF16.self) as NSString
        var words: [String] = []
        var depth = 0
        for match in outerWord.matches(in: bare as String, range: NSRange(location: 0, length: bare.length)) {
            let word = bare.substring(with: match.range).lowercased()
            if word == ")" { depth = max(0, depth - 1) }
            if depth > 0 { words[words.count - 1] += word + " " } else if word != ")" { words.append(word) }
            if word == "(" { depth += 1 }
        }
        return words
    }

    /// Whether `words` are plainly one statement. T-SQL needs no semicolon between two, and a change is not to run unseen
    /// beside a query. So any other word that can start a statement makes it not plain, even where it is a part of the
    /// first, as in `if ... else`. To let more run, know where a statement ends: no exceptions here for what does no harm.
    /// `endsInSemicolon` is whether one ends the words.
    static func isPlainlyOne(_ words: [String], endsInSemicolon: Bool = false) -> Bool {
        guard let first = words.first else { return true }
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        /// Two that start a statement only with what follows them. Alone they are in others: `case ... end`, `alter table t add a int`.
        func startsWithNext(_ index: Int) -> Bool {
            switch (words[index], word(index + 1)) {
            case ("end", "conversation"): true
            case ("add", "sensitivity"): word(index + 2) == "classification"
            case ("add", "signature"): word(index + 2) == "to"
            case ("add", "counter"): word(index + 2) == "signature"
            default: false
            }
        }
        // The server takes a routine or a view only as all of its batch.
        if makesModule(words) { return true }
        // After `with a as (...)` comes the statement it is for.
        guard let verb = first == "with" ? words.firstIndex(where: starting.contains) : 0 else { return true }
        // The server refuses a batch with a MERGE that anything but a semicolon ends.
        if words[verb] == "merge", endsInSemicolon { return true }
        let source = words[verb] == "insert" ? querySource(ofInsertAt: verb, in: words) : nil
        let isQuery = words[verb] == "select" || source != nil
        var needsSet = words[verb] == "update" && word(verb + 1) != "statistics"
        for index in words.indices.dropFirst(verb + 1) where starting.contains(words[index]) || startsWithNext(index) {
            switch words[index] {
            case "set" where needsSet: needsSet = false
            case "select" where index == source: continue
            case "select" where isQuery && (["union", "except", "intersect"].contains(word(index - 1))
                || word(index - 1) == "all" && word(index - 2) == "union"): continue
            // `drop table if exists a`: the statement has its query in parentheses.
            case "if" where words[verb] == "drop" && word(index + 1) == "exists" && !word(index + 2).isEmpty && !word(index + 2).hasPrefix("("): continue
            // `offset 5 rows fetch next 5 rows only`, and not the FETCH of a cursor.
            case "fetch" where isQuery && ["row", "rows"].contains(word(index - 1)) && ["row", "rows"].contains(word(index + 3)): continue
            default: return false
            }
        }
        return true
    }
}
