import DatabaseDriver
import Foundation

/// A part of a script that is sent as one, as sqlcmd and Microsoft's own tools
/// send it: a variable lives for its batch, so it cannot go statement by statement.
struct SQLServerBatch: Equatable {
    var text: String
    /// Where `text` starts in the script, in code points.
    var offset: Int
    /// How many times it runs: the number after its `GO`.
    var count: Int
    /// Its bare words, in lower case: none from strings, comments and quoted names.
    var words: [Word]
    /// Whether it starts with a name in quotes, or with the dots before one, `..[purge]`:
    /// that is then a procedure to run, and not in `words`.
    var startsWithQuotedName = false
    /// Whether a name in quotes in it is a temporary one: `[#t]`.
    var hasQuotedTemporaryName = false
    /// Whether it runs a text as SQL, as `exec('...')` does. An error in that has a line of the text, and does not say so.
    var runsText = false

    struct Word: Equatable {
        var text: String
        /// Whether it is inside parentheses.
        var isNested: Bool
    }

    /// Splits a script at its `GO` lines, but not those in a string, a
    /// comment or a quoted name. A batch with nothing in it is left out.
    static func batches(in sql: String) -> [SQLServerBatch] {
        let units = Array(sql.utf16)
        var bare = units
        var temporary: [Int] = []
        let tokens = SQLTokenizer.tokens(in: units, dialect: .sqlServer)
        for token in tokens where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            let isName = token.kind == .quotedIdentifier
            if isName, token.range.location + 1 < units.count, units[token.range.location + 1] == 0x23 { temporary.append(token.range.location) }
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) {
                // Something other than a space for what is not a comment, so that no `GO` stands alone beside it.
                bare[index] = token.kind == .comment ? commentUnit : isName ? nameUnit : quotedUnit
            }
        }

        var batches: [SQLServerBatch] = []
        var start = 0
        var counted = 0
        var offset = 0
        func close(at end: Int, count: Int) {
            while counted < start {
                let isSecondOfPair = UTF16.isTrailSurrogate(units[counted]) && counted > 0 && UTF16.isLeadSurrogate(units[counted - 1])
                if !isSecondOfPair { offset += 1 }
                counted += 1
            }
            guard let first = bare[start..<end].first(where: { !isSpace($0) && $0 != commentUnit && $0 != 0x3B }) else { return }
            let words = words(in: bare[start..<end])
            batches.append(SQLServerBatch(
                text: String(decoding: units[start..<end], as: UTF16.self), offset: offset, count: count, words: words,
                startsWithQuotedName: first == nameUnit || first == 0x2E, hasQuotedTemporaryName: temporary.contains { (start..<end).contains($0) },
                runsText: runsText(bare[start..<end], words)))
        }

        for separator in SQLScript.separators(in: units, tokens: tokens, dialect: .sqlServer) {
            close(at: separator.line.lowerBound, count: separator.count)
            start = separator.line.upperBound
        }
        close(at: units.count, count: 1)
        return batches
    }

    private static let commentUnit: UInt16 = 1
    private static let quotedUnit: UInt16 = 2
    private static let nameUnit: UInt16 = 3

    private static func runsText(_ bare: ArraySlice<UInt16>, _ words: [Word]) -> Bool {
        if words.contains(where: { $0.text == "sp_executesql" }) { return true }
        guard words.contains(where: { ["exec", "execute"].contains($0.text) }) else { return false }
        // The 1 is `commentUnit`.
        return String(decoding: bare, as: UTF16.self).range(of: #"\bexec(ute)?[\s\x01]*\("#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func words(in bare: ArraySlice<UInt16>) -> [Word] {
        var words: [Word] = []
        var depth = 0
        let text = String(decoding: bare, as: UTF16.self) as NSString
        for match in wordOrParenthesis.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            switch text.substring(with: match.range) {
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case let word: words.append(Word(text: word.lowercased(), isNested: depth > 0))
            }
        }
        return words
    }

    private static let wordOrParenthesis = try! NSRegularExpression(pattern: SQLDialect.transactNumber + #"|[\w@#$]+|[()]"#)

    private static func isSpace(_ unit: UInt16) -> Bool {
        UnicodeScalar(unit).map(Character.init)?.isWhitespace ?? false
    }
}

// What a batch does, as far as its words tell. SQL Server needs no semicolon
// between statements, so where one ends is not known.
extension SQLServerBatch {
    func mentions(_ some: Set<String>) -> Bool { word(of: some) != nil }

    /// The first of `some` in it that is not a part of a query's hints: `merge join`, `use plan`.
    private func word(of some: Set<String>) -> String? {
        words.indices.first { index in
            guard some.contains(words[index].text) else { return false }
            switch words[index].text {
            case "merge": return index + 1 == words.count || !["join", "union"].contains(words[index + 1].text)
            case "use": return !words[index].isNested
            default: return true
            }
        }.map { words[$0].text }
    }

    /// Whether it is one query and nothing else, so nothing comes after its result.
    var isOneQuery: Bool { onlyReads && queries == 1 }

    /// How many queries start in it, outside of parentheses.
    private var queries: Int {
        let outer = words.filter { !$0.isNested }.map(\.text)
        return outer.indices.count { index in
            guard outer[index] == "select" else { return false }
            let before = outer[..<index].suffix(2)
            return !["union", "except", "intersect"].contains(before.last) && Array(before) != ["union", "all"]
        }
    }

    /// Whether it holds only queries: leaving some of them out changes nothing.
    var onlyReads: Bool {
        guard let first = words.first?.text, first == "select" || first == "with" else { return false }
        return !mentions(Self.changing) && !mentions(Self.alsoStarting)
    }

    /// More of those, which a query can have as well, as the name of a column.
    private static let alsoStarting: Set<String> = [
        "disable", "enable", "open", "close", "deallocate", "receive", "send", "conversation",
    ]

    /// Whether it runs a procedure, whose statements are not seen here.
    var runsProcedure: Bool {
        if startsWithQuotedName || mentions(["exec", "execute"]) { return !makesModule }
        guard let first = words.first?.text else { return false }
        // What starts a batch and is no statement is a procedure's name.
        return !Self.changing.contains(first) && !Self.alsoStarting.contains(first) && !["select", "with"].contains(first)
    }

    /// Words that start something other than a query. All but the last are
    /// reserved, so none of them is a bare name.
    private static let changing: Set<String> = [
        "add", "alter", "backup", "begin", "bulk", "checkpoint", "commit", "create", "dbcc", "declare", "delete", "deny", "drop", "exec",
        "execute", "goto", "grant", "if", "insert", "into", "kill", "merge", "print", "raiserror", "readtext", "reconfigure",
        "restore", "return", "revert", "revoke", "rollback", "save", "set", "setuser", "shutdown", "truncate", "update",
        "updatetext", "use", "waitfor", "while", "writetext", "throw",
    ]

    /// Whether the session can be another one after it: in a transaction or
    /// out of one, or with other options.
    var mayChangeSession: Bool {
        guard !startsWithQuotedName else { return true }
        guard let first = words.first?.text else { return false }
        let known: Set = ["select", "with", "insert", "update", "delete", "merge", "create", "alter", "drop", "truncate", "print", "declare", "if"]
        // Anything else that comes first can be a procedure's name. The SET of an UPDATE is not one of an option.
        return !known.contains(first) || setsOption || mentions(["tran", "transaction", "commit", "rollback", "use", "exec", "execute", "work"])
    }

    /// Whether a statement of it may both change rows and give some back. Stopping
    /// that one undoes it. The text does not say that a trigger gives rows, so each change may.
    var mayReturnWhatItChanges: Bool { mentions(["insert", "update", "delete", "merge", "receive"]) }

    /// Whether the first thing it does is a query, whose rows are then the first to come.
    var startsWithQuery: Bool { !startsWithQuotedName && words.first?.text == "select" }

    /// Whether it makes a routine or a view, which is then all it does.
    var makesModule: Bool {
        let first = words.prefix(4).map(\.text)
        guard let start = first.first, start == "create" || start == "alter" else { return false }
        let kind = first.dropFirst().first { $0 != "or" && $0 != "alter" }
        return kind.map(["procedure", "proc", "function", "trigger", "view"].contains) ?? false
    }

    /// Put before a batch, it makes the server say that the batch has begun. On the same line, so that the lines of
    /// errors stay as they are, and with a semicolon, which a `WITH` after it needs.
    static let signal = "raiserror('', 0, \(signalState)) with nowait; "
    static let signalState: Int32 = 176

    /// Whether `signal` can go before it and change nothing. Not where the batch has to start with what it starts
    /// with, as a routine, a view or the bare name of a procedure does, nor where it asks about the
    /// statement before it, also in a text that it runs. So only for what is known to be fine.
    /// A procedure that asks for the `@@ROWCOUNT` of the batch before it gets 0, as nothing here tells. Without
    /// the signal a stop of any procedure would be a guess, and a long one is what most needs a stop.
    var takesSignal: Bool {
        guard !startsWithQuotedName, let first = words.first?.text,
            !["@@rowcount", "rowcount_big", "@@error"].contains(where: { text.range(of: $0, options: .caseInsensitive) != nil }) else { return false }
        if first == "create" || first == "alter" {
            return words.dropFirst().first.map { ["table", "index", "unique", "clustered", "nonclustered", "database"].contains($0.text) } ?? false
        }
        return first == "select" || first == "with" || Self.changing.contains(first)
    }

    /// Whether it may turn on that plans or times are sent with the results, or that nothing is run.
    var changesWhatIsRun: Bool {
        mentions(["showplan_all", "showplan_text", "showplan_xml", "noexec", "parseonly", "fmtonly"])
            || zip(words, words.dropFirst()).contains { $0.text == "set" && $1.text == "statistics" }
    }

    /// Whether it may leave something in the session that a new one would not have.
    var mayLeaveSomething: Bool {
        if hasQuotedTemporaryName || words.contains(where: { $0.text.hasPrefix("#") }) { return true }
        // A key or a cursor that is open is the session's.
        if mentions(["symmetric", "cursor"]) { return true }
        if mentions(["sp_set_session_context", "context_info", "sp_getapplock", "sp_setapprole", "setuser"]) { return true }
        return setsOption || zip(words, words.dropFirst()).contains { word, next in
            (["exec", "execute"].contains(word.text) && next.text == "as") || (word.text == "open" && next.text == "master")
        }
    }

    /// Whether it has a `SET` of the session's: not that of an `UPDATE`, nor of a variable.
    private var setsOption: Bool {
        zip(words, words.dropFirst()).contains { $0.text == "set" && Self.options.contains($1.text) }
    }

    private static let options: Set<String> = [
        "ansi_defaults", "ansi_nulls", "ansi_null_dflt_off", "ansi_null_dflt_on", "ansi_padding", "ansi_warnings", "arithabort",
        "arithignore", "concat_null_yields_null", "cursor_close_on_commit", "datefirst", "dateformat", "deadlock_priority",
        "fmtonly", "forceplan", "identity_insert", "implicit_transactions", "language", "lock_timeout", "nocount", "noexec",
        "numeric_roundabort", "parseonly", "query_governor_cost_limit", "quoted_identifier", "rowcount", "showplan_all",
        "showplan_text", "showplan_xml", "statistics", "textsize", "tran", "transaction", "xact_abort",
    ]

    /// Why this may not run where nothing may be changed; nil when it may. It
    /// runs in a transaction that is rolled back, so what is refused is what could
    /// end that one or reach past it. The words are reserved, so no
    /// column is refused, but for `next value`, which is looked for as three.
    static func refusal(toRead sql: String) -> String? {
        let batches = batches(in: sql)
        guard batches.count == 1, let batch = batches.first, batch.count == 1 else { return "Only one query can be exported at a time." }
        guard !batch.startsWithQuotedName, let first = batch.words.first?.text, first == "select" || first == "with" else {
            return "Only a query that starts with SELECT or WITH can be exported."
        }
        let refused = changing.union(["openquery", "openrowset", "opendatasource"])
        if let word = batch.word(of: refused) {
            return "A query with \(word.uppercased()) in it cannot be exported, as it could change something."
        }
        let texts = batch.words.map(\.text)
        for index in texts.indices.dropLast(2) where Array(texts[index...index + 2]) == ["next", "value", "for"] {
            // A sequence does not go back with the transaction.
            return "A query with NEXT VALUE FOR in it cannot be exported, as it could change something."
        }
        // It would write the rows of the first, and leave the others out.
        guard batch.queries <= 1 else { return "Only one query can be exported at a time." }
        return nil
    }
}

// MARK: - Positions

extension SQLServerBatch {
    /// Where in the batch an error is, in code points from 1. The server
    /// gives the line the statement starts on, so it is the start of that, or what the
    /// message names, when it is there once on that line or else once from there on.
    func position(line: Int, message: String) -> Int? {
        let scalars = Array(text.unicodeScalars)
        guard line >= 1 else { return nil }
        var start = 0
        for _ in 1..<line {
            guard let end = scalars[start...].firstIndex(of: "\n") else { return nil }
            start = end + 1
        }
        let end = scalars[start...].firstIndex { $0 == "\n" || $0 == "\r" } ?? scalars.count
        if let name = Self.quoted(in: message) {
            // `dbo.orders` can be written with brackets, and its last part is still there.
            for part in [name, name.split(separator: ".").last.map(String.init) ?? name] {
                let part = Array(part.unicodeScalars)
                if let found = Self.only(part, in: scalars[start..<end]) ?? Self.only(part, in: scalars[start...]) { return found + 1 }
            }
        }
        return (scalars[start..<end].firstIndex { !$0.properties.isWhitespace } ?? start) + 1
    }

    /// Finds the places of many errors, with the text read once. A name is looked for on the error's line only: to look
    /// through the rest of a large script for each of a thousand errors takes minutes.
    struct Places {
        private let scalars: [Unicode.Scalar]
        private var lines = [0]
        private let offset: Int

        init(_ batch: SQLServerBatch) {
            scalars = Array(batch.text.unicodeScalars)
            offset = batch.offset
            for (index, scalar) in scalars.enumerated() where scalar == "\n" { lines.append(index + 1) }
        }

        /// In the whole script, in code points from 1.
        func position(line: Int, message: String) -> Int? {
            guard lines.indices.contains(line - 1) else { return nil }
            let text = scalars[lines[line - 1]..<(line < lines.count ? lines[line] - 1 : scalars.count)]
            if let name = SQLServerBatch.quoted(in: message) {
                for part in [name, name.split(separator: ".").last.map(String.init) ?? name] {
                    if let found = SQLServerBatch.only(Array(part.unicodeScalars), in: text) { return offset + found + 1 }
                }
            }
            return offset + (text.firstIndex { !$0.properties.isWhitespace } ?? text.startIndex) + 1
        }
    }

    /// What a message has in quotes, when it is one thing: `Invalid column name 'x'.`
    private static func quoted(in message: String) -> String? {
        let parts = message.split(separator: "'", omittingEmptySubsequences: false)
        return parts.count == 3 && !parts[1].isEmpty ? String(parts[1]) : nil
    }

    /// The one place `name` is at as a whole word; nil when there is none, or another.
    private static func only(_ name: [Unicode.Scalar], in line: ArraySlice<Unicode.Scalar>) -> Int? {
        func isWord(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isAlphabetic || scalar.properties.numericType != nil || "_@#$".unicodeScalars.contains(scalar) }
        func same(_ one: Unicode.Scalar, _ other: Unicode.Scalar) -> Bool { one.properties.lowercaseMapping == other.properties.lowercaseMapping }
        guard let first = name.first, let last = name.last, line.count >= name.count else { return nil }
        var found: Int?
        for start in line.startIndex...(line.endIndex - name.count) {
            let end = start + name.count
            guard zip(line[start..<end], name).allSatisfy(same) else { continue }
            if isWord(first), start > line.startIndex, isWord(line[start - 1]) { continue }
            if isWord(last), end < line.endIndex, isWord(line[end]) { continue }
            guard found == nil else { return nil }
            found = start
        }
        return found
    }
}
