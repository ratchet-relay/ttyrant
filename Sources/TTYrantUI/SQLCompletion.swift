import DatabaseDriver
import Foundation

/// What can be offered to finish the word at the cursor: a guess from the
/// words around it, not a parse, so SQL that is half written still gets one.
/// It names no database: keywords come from the dialect, names from the
/// catalog that was read.
struct SQLCompletion: Equatable {
    struct Item: Equatable {
        enum Kind: Equatable {
            case keyword
            case type
            /// One the database comes with.
            case function
            /// A schema, a table, a view, a column or a routine, or an
            /// argument or a variable of the routine being written.
            case object(CatalogNode)
        }

        var kind: Kind
        /// What the list shows.
        var title: String
        /// More about it, such as a column's type.
        var detail: String?
        /// What is written in place of what was typed.
        var text: String
        /// How far before the end of that the cursor goes, to be inside a
        /// function's parentheses.
        var caretFromEnd = 0
        /// Whether what was typed may as well be a name that is not known here, so that Return leaves it.
        var isGuess = false
    }

    /// What the names come from.
    struct Names {
        /// What the driver's `catalog()` gave: schemas, or tables where there
        /// are none. Empty when it has not been read.
        var catalog: [CatalogNode] = []
        var hasSchemas = true
        /// The schema unqualified names land in, when known.
        var schema: String?
        var database: String?
        var isSystemSchema: (String) -> Bool = { _ in false }
        /// For an editor of a routine or a trigger: how to read the arguments
        /// and variables that its body can use from its text.
        var routineSyntax: RoutineSyntax?
        /// What `NEW` and `OLD` have in the trigger being written.
        var triggerColumns: [CatalogNode] = []

        /// The schemas, the one unqualified names land in first and the server's own last.
        var schemas: [CatalogNode] {
            guard hasSchemas else { return [] }
            func rank(_ schema: CatalogNode) -> Int { isCurrent(schema) ? 0 : isSystemSchema(schema.name) ? 2 : 1 }
            return catalog.enumerated()
                .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
                .map(\.element)
        }

        /// Whether names in it need no schema before them. When it is not known
        /// where they land, only if there is nowhere else.
        func isCurrent(_ schema: CatalogNode) -> Bool {
            if let current = self.schema { return schema.name == current }
            return !isSystemSchema(schema.name) && catalog.filter { !isSystemSchema($0.name) }.count == 1
        }
    }

    /// The most that is offered; more typing finds the rest.
    static let limit = CodeCompletions.limit

    /// What was typed of the name so far, in UTF-16 units: replaced on accepting.
    var range: NSRange
    var typed: String
    var items: [Item]

    /// Nil when there is nothing to offer at `cursor`. With nothing typed yet
    /// there is only something after a dot, or when `isAsked` for.
    static func at(
        _ cursor: Int, in text: String, dialect: SQLDialect, names: Names, isAsked: Bool = false
    ) -> SQLCompletion? {
        let units = Array(text.utf16)
        guard cursor >= 0, cursor <= units.count else { return nil }
        // In the middle of a word there is no telling what is to be replaced.
        if cursor < units.count, SQLWords.isWord(units[cursor], dialect) { return nil }
        // Each side on its own: a quote still open would take in all the rest.
        let batch = batch(around: cursor, in: units, dialect: dialect)
        // What is before the batch as spaces, so that each place stays what it is.
        let above = Array(repeating: 0x20, count: batch.lowerBound) + units[batch.lowerBound..<cursor]
        guard var before = SQLWords.words(in: above, dialect: dialect, of: .last) else { return nil }
        var rest = cursor
        var range = NSRange(location: cursor, length: 0)
        var typed = ""
        var isQuoted = false
        if let last = before.last, NSMaxRange(last.range) == cursor {
            switch last.kind {
            case .name(let name, let quoted, let isOpen):
                // A quoted name that is closed is finished.
                if quoted, !isOpen { return nil }
                typed = name
                isQuoted = quoted
                range = last.range
                before.removeLast()
                // An editor's or the user's own closing quote goes with it.
                if quoted, cursor < units.count,
                    let quote = dialect.identifierQuotes.first(where: { String($0.open).utf16.first == units[last.range.location] }),
                    String(quote.close).utf16.first == units[cursor]
                {
                    range.length += 1
                    rest += 1
                }
                // `@variable` and `:parameter`, but not the type in `::text`.
                if let mark = before.last, NSMaxRange(mark.range) == range.location,
                    mark.isMark("@") || (mark.isMark(":") && !(before.dropLast().last?.isMark(":") ?? false))
                {
                    return nil
                }
            case .variable(let name):
                return variables(name, at: last.range, in: units, batch, dialect: dialect)
            case .other:
                return nil
            case .mark:
                break
            }
        }

        // `sales.orders.` before what is typed, outermost first.
        var qualifiers: [String] = []
        while let dot = before.last, dot.isMark("."), let owner = before.dropLast().last, let name = owner.name {
            qualifiers.insert(name, at: 0)
            before.removeLast(2)
        }
        // A dot after something else, such as `(row).`.
        if before.last?.isMark(".") == true { return nil }
        guard isAsked || isQuoted || !typed.isEmpty || !qualifiers.isEmpty else { return nil }

        before = Array(before[(before.lastIndex { $0.isMark(";") }.map { $0 + 1 } ?? 0)...])
        var after = SQLWords.words(in: Array(units[rest..<max(rest, batch.upperBound)]), dialect: dialect, of: .first) ?? []
        if dialect.batchSeparator != nil {
            before = Array(before[lastStatement(in: before)...])
            after = Array(after[..<firstStatement(in: after)])
        }
        let place = SQLPlace(before: before, after: after, dialect: dialect)
        var finder = Finder(typed: typed, isQuoted: isQuoted, dialect: dialect, names: names, place: place)
        finder.locals = names.routineSyntax.flatMap { RoutineLocal.known(at: cursor, in: text, dialect: dialect, syntax: $0) }
        finder.hasParenthesis = rest < units.count && units[rest] == 40
        if place.takesTable, dialect.nameMarks.contains("#") {
            finder.temporaryTables = temporaryTables(in: units, dialect: dialect, apartFrom: range)
        }
        finder.find(after: qualifiers, before: before)
        let items = finder.ranked()
        return items.isEmpty ? nil : SQLCompletion(range: range, typed: typed, items: items)
    }

    // MARK: Scripts in batches

    /// Where the batch is that `cursor` is in; all of the text where the dialect has none.
    private static func batch(around cursor: Int, in units: [UInt16], dialect: SQLDialect) -> Range<Int> {
        guard dialect.batchSeparator != nil else { return 0..<units.count }
        func separators(_ part: ArraySlice<UInt16>) -> [SQLScript.Separator] {
            let part = Array(part)
            return SQLScript.separators(in: part, tokens: SQLTokenizer.tokens(in: part, dialect: dialect), dialect: dialect)
        }
        let start = separators(units[..<cursor]).last?.line.upperBound ?? 0
        return start..<(separators(units[cursor...]).first.map { cursor + $0.line.lowerBound } ?? units.count)
    }

    /// Where the last query of `words` starts that none before it can hold, as nothing need end a statement. Each
    /// `select` outside of parentheses is one, but for the second of a `union`.
    private static func lastStatement(in words: [SQLWord]) -> Int {
        var (depth, start) = (0, 0)
        for index in words.indices {
            if words[index].isMark("(") { depth += 1 }
            if words[index].isMark(")") { depth -= 1 }
            if depth == 0, startsQuery(index, in: words) { start = index }
        }
        return start
    }

    /// Where the next such query starts, after a cursor that may be in parentheses.
    private static func firstStatement(in words: [SQLWord]) -> Int {
        var depth = 0
        for index in words.indices {
            if words[index].isMark("(") { depth += 1 }
            if words[index].isMark(")") { depth -= 1 }
            if depth <= 0, startsQuery(index, in: words) { return index }
        }
        return words.count
    }

    private static func startsQuery(_ index: Int, in words: [SQLWord]) -> Bool {
        guard words[index].word == "select" else { return false }
        let before = index > 0 ? words[index - 1].word : nil
        return !["union", "except", "intersect"].contains(before) && !(before == "all" && index > 1 && words[index - 2].word == "union")
    }

    /// The variables of the batch, in the order they are named, and then the server's own. `range` is the one being typed.
    private static func variables(_ typed: String, at range: NSRange, in units: [UInt16], _ batch: Range<Int>, dialect: SQLDialect) -> SQLCompletion? {
        let text = Array(units[batch])
        let tokens = SQLTokenizer.tokens(in: text, dialect: dialect)
        func written(_ range: NSRange) -> String { String(decoding: text[range.location..<NSMaxRange(range)], as: UTF16.self) }
        var seen: Set<String> = []
        var items: [Item] = []
        func add(_ name: String, type: String?) {
            guard name.lowercased().hasPrefix(typed.lowercased()), seen.insert(name.lowercased()).inserted, items.count < limit else { return }
            items.append(Item(
                kind: .object(CatalogNode(name: name, kind: RoutineLocal.Kind.variable.rawValue)), title: name, detail: type, text: name))
        }
        for (index, token) in tokens.enumerated() where token.kind == .parameter {
            let name = written(token.range)
            // Only where it is declared does a type follow it.
            guard name.count > 1, !name.hasPrefix("@@"), token.range.location + batch.lowerBound != range.location else { continue }
            let next = tokens[(index + 1)...].first { $0.kind != .keyword || written($0.range).lowercased() != "as" }
            let type = next.flatMap { $0.kind == .typeName ? written($0.range) : nil }
            add(name, type: type)
        }
        for name in dialect.globalVariables.sorted() { add(name, type: nil) }
        // The one that is typed whole is first.
        if let whole = items.firstIndex(where: { $0.text.caseInsensitiveCompare(typed) == .orderedSame }) { items.insert(items.remove(at: whole), at: 0) }
        return items.isEmpty ? nil : SQLCompletion(range: range, typed: typed, items: items)
    }

    /// The temporary tables that a script names, which outlive their batch.
    private static func temporaryTables(in units: [UInt16], dialect: SQLDialect, apartFrom typed: NSRange) -> [String] {
        var seen: Set<String> = []
        return (SQLWords.words(in: units + [10], dialect: dialect) ?? []).compactMap { word in
            guard let name = word.name, name.hasPrefix("#"), name.count > 1, word.range != typed, seen.insert(name.lowercased()).inserted else { return nil }
            return name
        }
    }

    /// Whether accepting would write what is there already.
    func isWritten(_ item: Item) -> Bool {
        item.text.caseInsensitiveCompare(typed) == .orderedSame
    }
}

/// One word, name or mark of some SQL. Comments are left out.
struct SQLWord {
    enum Kind {
        /// Its quotes taken off. `isOpen` when it has no closing one yet.
        case name(String, quoted: Bool, isOpen: Bool)
        /// As written, with its mark: `@id`.
        case variable(String)
        case mark(Character)
        /// A string, a number or a parameter.
        case other
    }

    var kind: Kind
    var range: NSRange

    var name: String? { if case .name(let name, _, _) = kind { name } else { nil } }
    /// A bare word, lowercased.
    var word: String? { if case .name(let name, false, _) = kind { name.lowercased() } else { nil } }
    func isMark(_ mark: Character) -> Bool { if case .mark(mark) = kind { true } else { false } }
}

enum SQLWords {
    static func isWordStart(_ unit: UInt16) -> Bool {
        switch unit {
        case 65...90, 97...122, 95: true
        default: unit > 127
        }
    }

    static func isWord(_ unit: UInt16, _ dialect: SQLDialect) -> Bool {
        isWordStart(unit) || (48...57).contains(unit) || unit == 36 || isMark(unit, dialect)
    }

    /// Whether names can have it in them besides: `#` of `#orders`.
    private static func isMark(_ unit: UInt16, _ dialect: SQLDialect) -> Bool {
        unit < 128 && !dialect.nameMarks.isEmpty && dialect.nameMarks.contains(Character(UnicodeScalar(UInt8(unit))))
    }

    /// Which statements to give the words of.
    enum Statements {
        case all
        /// Up to the first `;`, without it.
        case first
        /// From the last `;` on, with it.
        case last
    }

    /// Nil when the text ends in a comment.
    static func words(in units: [UInt16], dialect: SQLDialect, of statements: Statements = .all) -> [SQLWord]? {
        let tokens = SQLTokenizer.tokens(in: units, dialect: dialect, opensBodies: true)
        if let last = tokens.last, last.kind == .comment, NSMaxRange(last.range) >= units.count { return nil }
        // Strings are made at the end, only for the words that are asked for.
        enum Piece { case bare, quoted, variable, mark(Character), other }
        var pieces: [(piece: Piece, range: Range<Int>)] = []
        var index = 0
        var next = 0
        func add(_ piece: Piece, to end: Int) {
            pieces.append((piece, index..<end))
            index = end
        }
        while index < units.count {
            while next < tokens.count, tokens[next].range.location < index { next += 1 }
            if next < tokens.count, tokens[next].range.location == index, tokens[next].range.length > 0 {
                let end = min(NSMaxRange(tokens[next].range), units.count)
                switch tokens[next].kind {
                case .comment:
                    index = end
                    continue
                case .parameter where isMark(units[index], dialect):
                    add(.variable, to: end)
                    continue
                case .string, .number, .parameter:
                    add(.other, to: end)
                    continue
                case .quotedIdentifier:
                    add(.quoted, to: end)
                    continue
                case .keyword, .typeName:
                    break
                }
            }
            if isWordStart(units[index]) || isMark(units[index], dialect) {
                var end = index
                while end < units.count, isWord(units[end], dialect) { end += 1 }
                add(.bare, to: end)
            } else if let mark = UnicodeScalar(units[index]).map(Character.init), !mark.isWhitespace {
                if mark == ";" {
                    if statements == .first { break }
                    if statements == .last { pieces.removeAll(keepingCapacity: true) }
                }
                add(.mark(mark), to: index + 1)
            } else {
                index += 1
            }
        }
        return pieces.map { piece, range in
            var text: String { String(decoding: units[range], as: UTF16.self) }
            let kind: SQLWord.Kind
            switch piece {
            case .bare: kind = .name(text, quoted: false, isOpen: false)
            case .quoted:
                let (name, isOpen) = unquoted(text, dialect)
                kind = .name(name, quoted: true, isOpen: isOpen)
            case .variable: kind = .variable(text)
            case .mark(let mark): kind = .mark(mark)
            case .other: kind = .other
            }
            return SQLWord(kind: kind, range: NSRange(range))
        }
    }

    private static func unquoted(_ written: String, _ dialect: SQLDialect) -> (name: String, isOpen: Bool) {
        guard let quote = dialect.identifierQuotes.first(where: { $0.open == written.first }) else { return (written, false) }
        var name = ""
        var rest = written.dropFirst()
        while let character = rest.popFirst() {
            if character == quote.close {
                guard rest.first == quote.close else { return (name, false) }
                rest.removeFirst()
            }
            name.append(character)
        }
        return (name, true)
    }
}

/// Where in its statement the cursor is, and the tables that can be seen from there.
private struct SQLPlace {
    struct Table {
        /// As written: a schema first when there is one.
        var names: [String]
        var alias: String?
        /// The parentheses it is in, outermost first.
        var scope: [Int]
    }

    /// A table's name goes here.
    private(set) var takesTable = false
    /// And a query reads from it, so a function that gives rows can stand there too.
    private(set) var readsTable = false
    /// Between `select` and what ends its list, also inside a call there:
    /// a table that no `from` names yet can be meant.
    private(set) var isSelectList = false
    /// The word before the innermost open parenthesis.
    private(set) var opener: String?
    /// Those of the innermost query first.
    private(set) var tables: [Table] = []

    private struct Frame {
        var scope: Int
        var opener: String?
        /// In a list of tables, where a comma brings another.
        var listsTables = false
        var isSelectList = false
    }

    init(before: [SQLWord], after: [SQLWord], dialect: SQLDialect) {
        // The cursor stands for a word of its own, so what is on either side is not read as one name.
        let words = before + [SQLWord(kind: .other, range: NSRange())] + after
        let cursor = before.count
        var frames = [Frame(scope: 0)]
        var lastScope = 0
        var expectsTable = false
        var isRead = false
        /// In `create trigger`, until the `on` before its table.
        var isBeforeTriggerTable = false
        var isTriggerTable = false
        var scope: [Int] = []
        var found: [Table] = []

        func word(_ index: Int) -> String? { words.indices.contains(index) ? words[index].word : nil }
        /// A name, and no reserved word.
        func name(_ index: Int) -> String? {
            guard words.indices.contains(index) else { return nil }
            // The `using` of a MERGE is no alias of its target.
            if let word = words[index].word, dialect.keywords.contains(word) || (word == "using" && dialect.batchSeparator != nil) { return nil }
            return words[index].name
        }

        var index = 0
        while index < words.count {
            if index == cursor {
                takesTable = expectsTable
                readsTable = expectsTable && isRead
                opener = frames.last?.opener
                isSelectList = frames.last?.isSelectList ?? false
                scope = frames.map(\.scope)
                expectsTable = false
                index += 1
                continue
            }
            if expectsTable, let first = name(index) {
                expectsTable = false
                var names = [first]
                index += 1
                while index + 1 < words.count, words[index].isMark("."), let next = words[index + 1].name {
                    names.append(next)
                    index += 2
                }
                if word(index) == "as", name(index + 1) != nil { index += 1 }
                let alias = name(index)
                if alias != nil { index += 1 }
                // No query in the trigger reads from its table by that.
                if !isTriggerTable { found.append(Table(names: names, alias: alias, scope: frames.map(\.scope))) }
                isTriggerTable = false
                continue
            }
            expectsTable = false
            isRead = false
            let top = frames.count - 1
            if words[index].isMark("(") {
                lastScope += 1
                // A call's arguments are still in the list it is in.
                frames.append(Frame(scope: lastScope, opener: word(index - 1), isSelectList: frames[top].isSelectList))
            } else if words[index].isMark(")") {
                if frames.count > 1 { frames.removeLast() }
            } else if words[index].isMark(",") {
                expectsTable = frames[top].listsTables
                isRead = expectsTable
            } else if let current = words[index].word {
                switch current {
                case "from":
                    // `extract(year from at)` and `is distinct from`.
                    let isOperator = ["extract", "substring", "trim", "overlay"].contains(frames[top].opener)
                        || word(index - 1) == "distinct"
                    if !isOperator {
                        frames[top].isSelectList = false
                        frames[top].listsTables = true
                        expectsTable = true
                        isRead = word(index - 1) != "delete"
                    }
                case "apply" where ["cross", "outer"].contains(word(index - 1)), "merge" where dialect.batchSeparator != nil && word(index + 1) != "into":
                    expectsTable = true
                    isRead = current == "apply"
                case "join", "straight_join":
                    expectsTable = true
                    isRead = true
                case "apply" where ["cross", "outer"].contains(word(index - 1)) && dialect.unreservedKeywords.contains("apply"):
                    expectsTable = true
                    isRead = true
                case "into":
                    frames[top].isSelectList = false
                    expectsTable = true
                case "update":
                    // `for update`, `on update`, `do update`, `on duplicate key update`.
                    expectsTable = !["for", "on", "do", "key", "no", "or", "before", "after"].contains(word(index - 1))
                case "trigger":
                    isBeforeTriggerTable = word(0) == "create" && word(index - 1) != "returns"
                case "on" where isBeforeTriggerTable:
                    isBeforeTriggerTable = false
                    isTriggerTable = true
                    expectsTable = true
                case "table":
                    expectsTable = !["create", "temporary", "temp", "unlogged"].contains(word(index - 1))
                case "using":
                    // `delete from a using b`, not `join b using (id)`.
                    expectsTable = index + 1 >= words.count || !words[index + 1].isMark("(")
                    frames[top].listsTables = expectsTable
                    isRead = expectsTable
                case "union", "intersect", "except":
                    // Another query, which sees none of the tables before it.
                    lastScope += 1
                    frames[top].scope = lastScope
                    frames[top].listsTables = false
                    frames[top].isSelectList = false
                case "select", "set", "where", "group", "having", "order", "limit", "values", "returning", "window", "with":
                    frames[top].listsTables = false
                    frames[top].isSelectList = current == "select"
                default:
                    break
                }
            }
            index += 1
        }
        tables = found.filter { scope.starts(with: $0.scope) }.enumerated()
            .sorted { ($1.element.scope.count, $0.offset) < ($0.element.scope.count, $1.offset) }
            .map(\.element)
    }
}

/// Gathers what goes in a place and matches what was typed.
private struct Finder {
    let typed: String
    let isQuoted: Bool
    let dialect: SQLDialect
    let names: SQLCompletion.Names
    let place: SQLPlace
    /// The cursor is right before one, so a call needs none of its own.
    var hasParenthesis = false
    /// The arguments and variables known here; nil outside of a body.
    var locals: [RoutineLocal]?
    /// The `#orders` that the text names.
    var temporaryTables: [String] = []
    /// After `execute function`, where only a trigger's can stand.
    private var takesTriggerFunction = false
    /// After `drop function` and the like, where one is named and not called.
    private var namesFunction = false

    /// How well a name answers what was typed, best first.
    private enum Match: Int {
        case whole, start, inside
    }

    private var found: [(item: SQLCompletion.Item, match: Match)] = []

    init(typed: String, isQuoted: Bool, dialect: SQLDialect, names: SQLCompletion.Names, place: SQLPlace) {
        self.typed = typed
        self.isQuoted = isQuoted
        self.dialect = dialect
        self.names = names
        self.place = place
    }

    /// The best first, and otherwise in the order they were found.
    func ranked() -> [SQLCompletion.Item] {
        found.enumerated()
            .sorted { ($0.element.match.rawValue, $0.offset) < ($1.element.match.rawValue, $1.offset) }
            .prefix(SQLCompletion.limit)
            .map(\.element.item)
    }

    mutating func find(after qualifiers: [String], before: [SQLWord]) {
        takesTriggerFunction = ["function", "procedure"].contains(before.last?.word) && before.dropLast().last?.word == "execute"
        namesFunction = before.last?.word == "function"
        guard qualifiers.isEmpty else { return addMembers(of: qualifiers, isCall: isCall(before.last)) }
        if place.takesTable {
            // `select ... into` sets variables in a body, `insert into` does not.
            if locals != nil, before.last?.word == "into", !Self.beforeIntoTable.contains(before.dropLast().last?.word ?? "") {
                return addLocals()
            }
            addTables()
            if takesTableFunction {
                addRoutines(.function)
                addFunctions(dialect.tableFunctions)
            }
            return
        }
        guard let last = before.last else {
            addKeywords()
            // `total := 1`.
            return addLocals()
        }
        if isCall(last) { return addRoutines(.procedure) }
        if case .variable = last.kind, declares(before) { return addTypes() }
        // `convert(int, a)`, where MySQL has the type last.
        if isTransact, last.isMark("("), ["convert", "try_convert"].contains(place.opener) { return addTypes() }
        if takesTriggerFunction { return addRoutines(.function) }

        let first = before.first?.word
        let definesTable = first == "create" || first == "alter"
        if last.isMark(":"), before.dropLast().last?.isMark(":") == true { return addTypes() }
        if ["returns", "setof"].contains(last.word) { return addTypes() }
        if last.word == "as" {
            // A name of the user's own goes here, unless it is a cast or what a view is made of.
            if ["cast", "try_cast", "parse", "try_parse"].contains(place.opener) { return addTypes() }
            if definesTable { addKeywords() }
            return
        }
        let endsCase = endsCase(before)
        if endsCase || endsValue(last, before: before) {
            // An alias may be meant, which Return must not turn into a keyword.
            let isStar = last.isMark("*")
            guard isStar || typed.isEmpty || typed.count > 1 else { return }
            if definesTable, !endsCase, last.name != nil { addTypes() }
            return addKeywords()
        }
        addColumns()
        addLocals()
        for table in place.tables {
            guard let node = node(of: table) else { continue }
            add(node, title: table.alias ?? node.name, detail: table.alias == nil ? node.kind : node.name)
        }
        // The `from` is often written last.
        if place.isSelectList { addTables(isValue: true) }
        addRoutines(.function)
        addFunctions(dialect.functions)
        // `left` is both, and a value goes here.
        let count = found.count
        addKeywords(except: dialect.functions)
        // `seq` may be a column as well as the start of `sequence`. After `begin` or `order` only a keyword goes.
        guard isTransact, names.catalog.isEmpty, last.word.map(Self.beforeValue.contains) ?? true else { return }
        for index in count..<found.count { found[index].item.isGuess = true }
    }

    /// The words of T-SQL that a value comes after, such as the name of a column.
    private static let beforeValue: Set<String> = [
        "all", "and", "between", "by", "case", "distinct", "else", "having", "if", "in", "like", "not", "on", "or", "output", "print",
        "return", "select", "set", "then", "when", "where", "while",
    ]

    private var isTransact: Bool { dialect.batchSeparator != nil }

    /// Whether the variable that `before` ends in is being declared there, so that its type comes next.
    private func declares(_ before: [SQLWord]) -> Bool {
        let before = before.dropLast()
        guard let last = before.last else { return false }
        if last.word == "declare" { return true }
        if last.isMark(",") {
            // Back over the list it is in, to the word that starts the statement.
            var depth = 0
            for word in before.reversed() {
                if word.isMark(")") { depth += 1 }
                if word.isMark("(") { depth -= 1 }
                if depth < 0 { break }
                if depth == 0, let word = word.word, QueryText.starting.contains(word) {
                    if word == "declare" { return true }
                    break
                }
            }
        }
        // The arguments of a routine are before its `as`, which is not that of `@a as int`.
        guard let routine = before.indices.dropFirst().last(where: {
            ["procedure", "proc", "function"].contains(before[$0].word) && ["create", "alter"].contains(before[$0 - 1].word)
        }) else { return false }
        return !before.indices[(routine + 1)...].contains { index in
            guard before[index].word == "as" else { return false }
            if case .variable = before[index - 1].kind { return false }
            return true
        }
    }

    /// Whether a procedure's name comes next.
    private func isCall(_ word: SQLWord?) -> Bool { word?.word.map(dialect.callWords.contains) ?? false }

    private static let beforeIntoTable: Set<String> = [
        "insert", "ignore", "low_priority", "high_priority", "delayed", "replace", "merge",
    ]

    /// Whether a value or a name is complete before the cursor, so that only
    /// a keyword or an alias can follow.
    private func endsValue(_ last: SQLWord, before: [SQLWord]) -> Bool {
        switch last.kind {
        case .other, .variable: return true
        case .name(_, let quoted, _):
            guard !quoted, let word = last.word else { return true }
            // Such as `loop`, which is a plain name outside of a body.
            if locals != nil, dialect.bodyLanguages.contains(where: { $0.keywords.contains(word) }) { return false }
            // In T-SQL `sequence` and `row` are names of columns as well. After `output` comes a value.
            if isTransact, word != "output" { return !dialect.keywords.contains(word) }
            return !dialect.keywords.contains(word) && !dialect.unreservedKeywords.contains(word)
        case .mark(")"), .mark("]"): return true
        case .mark("*"):
            // Every column, not a product.
            guard let previous = before.dropLast().last else { return true }
            return previous.isMark(",") || previous.isMark(".") || previous.isMark("(")
                || ["select", "distinct", "all", "returning"].contains(previous.word)
        case .mark: return false
        }
    }

    /// Whether the last word is the `end` of a `case` that is a value. The
    /// `end` of a block or of a `case` statement comes after a `;`, so what it
    /// closes is not in `before`.
    private func endsCase(_ before: [SQLWord]) -> Bool {
        guard before.last?.word == "end" else { return false }
        // `case a when 1 then begin end`, a block with nothing in it.
        if locals != nil, before.dropLast().last?.word == "begin" { return false }
        var open = 0
        for index in before.indices.reversed() {
            // `t.end` is a column.
            if index > before.startIndex, before[index - 1].isMark(".") { continue }
            switch before[index].word {
            case "end": open += 1
            case "case":
                open -= 1
                if open == 0 { return true }
            default: break
            }
        }
        return false
    }

    /// Whether a function can stand where a table's name goes.
    private var takesTableFunction: Bool { place.readsTable && !dialect.tableFunctions.isEmpty }

    // MARK: Looking up

    private var schemas: [CatalogNode] { names.schemas }
    private func isCurrent(_ schema: CatalogNode) -> Bool { names.isCurrent(schema) }

    private func tables(in nodes: [CatalogNode]) -> [CatalogNode] {
        nodes.filter { node in CatalogObject.Kind(rawValue: node.kind).map { !$0.isRoutine } ?? false }
    }

    /// The one with that name, in its own case if there is one.
    private func named(_ name: String, in nodes: [CatalogNode]) -> CatalogNode? {
        nodes.first { $0.name == name } ?? nodes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func table(_ written: [String]) -> CatalogNode? {
        guard let name = written.last else { return nil }
        let owner = written.dropLast().last
        guard names.hasSchemas else {
            // Only this database's tables are known.
            if let owner, let database = names.database, owner.caseInsensitiveCompare(database) != .orderedSame { return nil }
            return named(name, in: tables(in: names.catalog))
        }
        if let owner { return named(owner, in: names.catalog).flatMap { named(name, in: tables(in: $0.children)) } }
        return schemas.lazy.compactMap { named(name, in: tables(in: $0.children)) }.first
    }

    private func node(of table: SQLPlace.Table) -> CatalogNode? { self.table(table.names) }

    /// The schema `table` finds a table written so in.
    private func schema(of written: [String]) -> CatalogNode? {
        guard names.hasSchemas, let name = written.last else { return nil }
        if let owner = written.dropLast().last { return named(owner, in: names.catalog) }
        return schemas.first { named(name, in: tables(in: $0.children)) != nil }
    }

    private func columns(of table: CatalogNode) -> [CatalogNode] { table.children.filter { $0.kind == "column" } }

    // MARK: Adding

    private func match(_ name: String) -> Match? {
        if typed.isEmpty { return .start }
        guard let range = name.range(of: typed, options: .caseInsensitive) else { return nil }
        if range.lowerBound == name.startIndex { return range.upperBound == name.endIndex ? .whole : .start }
        // One letter is inside nearly everything.
        return typed.count > 1 ? .inside : nil
    }

    private func written(_ name: String) -> String {
        guard isQuoted, let quote = dialect.identifierQuotes.first else { return dialect.identifier(name) }
        let close = String(quote.close)
        return "\(quote.open)\(name.replacingOccurrences(of: close, with: close + close))\(close)"
    }

    private mutating func add(_ node: CatalogNode, title: String? = nil, detail: String?, owner: String? = nil) {
        let name = title ?? node.name
        guard let match = match(name) else { return }
        let prefix = owner.map { dialect.identifier($0) + "." } ?? ""
        found.append((.init(kind: .object(node), title: name, detail: detail, text: prefix + written(name)), match))
    }

    /// Written as they were declared.
    private mutating func addLocals() {
        for local in locals ?? [] {
            guard let match = match(local.name) else { continue }
            let node = CatalogNode(name: local.name, kind: local.kind.rawValue, detail: local.type)
            found.append((
                .init(
                    kind: .object(node), title: local.title, detail: local.type.isEmpty ? nil : local.type,
                    text: isQuoted ? written(local.name) : local.written), match))
        }
    }

    /// What is in the table, alias or schema before a dot.
    private mutating func addMembers(of qualifiers: [String], isCall: Bool) {
        if qualifiers.count == 1, !place.takesTable {
            let name = qualifiers[0]
            let written = place.tables.first {
                // An alias hides the table's own name.
                ($0.alias ?? $0.names.last)?.caseInsensitiveCompare(name) == .orderedSame
            }
            if let written {
                for column in node(of: written).map(columns) ?? [] { add(column, detail: column.detail) }
                return
            }
        }
        if qualifiers.count == 1, !place.takesTable, !names.triggerColumns.isEmpty, ["new", "old"].contains(qualifiers[0].lowercased()) {
            for column in names.triggerColumns { add(column, detail: column.detail) }
            return
        }
        if qualifiers.count == 1 {
            let isDatabase = names.database?.caseInsensitiveCompare(qualifiers[0]) == .orderedSame
            let inside = names.hasSchemas ? named(qualifiers[0], in: names.catalog)?.children : isDatabase ? names.catalog : nil
            if let inside {
                if !isCall, !takesTriggerFunction { for table in tables(in: inside) { add(table, detail: table.kind) } }
                if !place.takesTable || takesTableFunction { for routine in routines(isCall ? .procedure : .function, in: inside) { add(routine: routine) } }
                return
            }
        }
        // A table that no FROM names yet.
        guard !place.takesTable, let table = table(qualifiers) else { return }
        for column in columns(of: table) { add(column, detail: column.detail) }
    }

    /// Where a value goes (`isValue`), without the schemas and without the
    /// tables the query names, which are offered there as it knows them.
    private mutating func addTables(isValue: Bool = false) {
        // `Orders` is not `#Orders`: its mark has to be typed.
        for name in isValue || !(typed.isEmpty || typed.hasPrefix("#")) ? [] : temporaryTables { add(CatalogNode(name: name, kind: "table"), detail: "temporary table") }
        let named = isValue ? place.tables.compactMap { table in node(of: table).map { (schema: schema(of: table.names)?.name, name: $0.name) } } : []
        guard names.hasSchemas else {
            for table in tables(in: names.catalog) where !named.contains(where: { $0.name == table.name }) {
                add(table, detail: table.kind)
            }
            return
        }
        let schemas = schemas
        for schema in schemas where !names.isSystemSchema(schema.name) {
            let owner = isCurrent(schema) || isQuoted ? nil : schema.name
            // A quote already open leaves no room for a schema before it.
            if isQuoted, !isCurrent(schema) { continue }
            for table in tables(in: schema.children) where !named.contains(where: { $0 == (schema.name, table.name) }) {
                add(table, detail: owner ?? table.kind, owner: owner)
            }
        }
        if !isValue { for schema in schemas { add(schema, detail: "schema") } }
    }

    /// The columns of the tables in sight. One that several have is offered
    /// once for each, with the table before it.
    private mutating func addColumns() {
        let tables = place.tables.compactMap { table in
            node(of: table).map { (name: table.alias ?? table.names.last ?? $0.name, columns: columns(of: $0)) }
        }
        var counts: [String: Int] = [:]
        for table in tables { for column in table.columns { counts[column.name, default: 0] += 1 } }
        for table in tables {
            for column in table.columns {
                let isShared = counts[column.name, default: 0] > 1
                if isShared, isQuoted { continue }
                let detail = [isShared ? table.name : nil, column.detail].compactMap { $0 }.joined(separator: " · ")
                add(column, detail: detail, owner: isShared ? table.name : nil)
            }
        }
    }

    /// Those most typed, ahead of the rest of the alphabet.
    private static let common = [
        "select", "from", "where", "and", "or", "order", "group", "by", "join", "left", "inner", "on", "as", "insert",
        "into", "update", "set", "delete", "values", "limit", "having", "in", "is", "not", "null", "like", "distinct",
        "create", "table", "alter", "drop", "with", "case", "when", "then", "else", "end", "desc", "asc", "top", "exec",
    ]

    /// The user's own, those of other schemas with the schema before them.
    private mutating func addRoutines(_ kind: CatalogObject.Kind) {
        guard names.hasSchemas else {
            for routine in routines(kind, in: names.catalog) { add(routine: routine) }
            return
        }
        for schema in schemas where !names.isSystemSchema(schema.name) {
            for routine in routines(kind, in: schema.children) {
                let needsSchema = !isCurrent(schema) || (dialect.functionsNeedSchema && kind == .function && !Self.givesRows(routine))
                if isQuoted, needsSchema { continue }
                add(routine: routine, owner: needsSchema ? schema.name : nil)
            }
        }
    }

    /// Without those only a trigger can call, or only those where one does.
    private func routines(_ kind: CatalogObject.Kind, in nodes: [CatalogNode]) -> [CatalogNode] {
        nodes.filter {
            $0.kind == kind.rawValue && ($0.detail == "trigger") == takesTriggerFunction
                && (kind != .function || !dialect.functionsNeedSchema || namesFunction || Self.givesRows($0) == place.takesTable)
        }
    }

    /// As the driver of a dialect whose `functionsNeedSchema` says it.
    private static func givesRows(_ function: CatalogNode) -> Bool { function.detail == "table" }

    private mutating func add(routine: CatalogNode, owner: String? = nil) {
        let signature = routine.signature ?? ""
        let written = routine.parameters.map { $0.map(SQLParameterHint.text).joined(separator: ", ") } ?? signature
        let arguments = ["(\(written))", routine.detail].compactMap { $0 }.joined(separator: " → ")
        // The schema first, where long arguments do not push it out of sight.
        let detail = [owner, arguments].compactMap { $0 }.joined(separator: " · ")
        let count = found.count
        add(routine, detail: detail, owner: owner)
        if found.count > count, dialect.callsHaveParentheses || routine.kind != CatalogObject.Kind.procedure.rawValue {
            call(count, takesArguments: !signature.isEmpty)
        }
    }

    /// Makes what an item writes a call.
    private mutating func call(_ index: Int, takesArguments: Bool) {
        guard !hasParenthesis else { return }
        found[index].item.text += "()"
        found[index].item.caretFromEnd = takesArguments ? 1 : 0
    }

    private mutating func addFunctions(_ functions: Set<String>) {
        let count = found.count
        add(functions.sorted { ($0.count, $0) < ($1.count, $1) }, as: .function)
        for index in count..<found.count {
            call(index, takesArguments: !dialect.functionsWithoutArguments.contains(found[index].item.title.lowercased()))
            // `month` may be a column, and no column is known that would come before the function.
            found[index].item.isGuess = isTransact && names.catalog.isEmpty
        }
    }

    private mutating func addKeywords(except others: Set<String> = []) {
        let all = dialect.keywords.union(dialect.unreservedKeywords).subtracting(others)
        add(Self.common.filter(all.contains) + all.subtracting(Self.common).sorted(), as: .keyword)
    }

    private mutating func addTypes() { add(dialect.typeNames.sorted(), as: .type) }

    private mutating func add(_ words: [String], as kind: SQLCompletion.Item.Kind) {
        guard !isQuoted else { return }
        // In capitals for those who type them so.
        let isUpper = typed.contains(where: \.isUppercase) && !typed.contains(where: \.isLowercase)
        for word in words {
            guard let match = match(word), match != .inside else { continue }
            let text = isUpper ? word.uppercased() : word
            found.append((.init(kind: kind, title: text, detail: nil, text: text), match))
        }
    }
}
