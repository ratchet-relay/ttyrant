import DatabaseDriver
import Foundation

/// The call the cursor is in, and what it takes: worked out from the words
/// before the cursor, as `SQLCompletion` does. Only for the user's own
/// functions and procedures, whose arguments the catalog has.
struct SQLParameterHint: Equatable {
    struct Overload: Equatable {
        var routine: CatalogNode
        /// The argument being written, by its place in the list.
        var current: Int?
        /// It takes as many arguments as are written, by the names written.
        var fits: Bool
    }

    /// Where the call's opening parenthesis is, in UTF-16 units, or where its name ends when it has none.
    var open: Int
    /// Those that fit first.
    var overloads: [Overload]

    /// An open parenthesis or bracket, and what came since.
    private struct Frame {
        var isParenthesis: Bool
        /// Where it is among the words.
        var index: Int
        /// The words of the argument being written.
        var argument: [SQLWord] = []
        var commas = 0
        /// The names in `name => value`, in lower case.
        var named: [String] = []

        /// The name when the argument being written is `name => value`, or
        /// the older `name := value`; `@name = value` where a procedure is called without parentheses.
        var currentName: String? {
            if !isParenthesis, argument.count > 1, case .variable(let name) = argument[0].kind, argument[1].isMark("=") {
                return name.lowercased()
            }
            guard argument.count > 2, let name = argument[0].name,
                (argument[1].isMark("=") && argument[2].isMark(">")) || (argument[1].isMark(":") && argument[2].isMark("="))
            else { return nil }
            return name.lowercased()
        }
        var isEmpty: Bool { commas == 0 && argument.isEmpty }
    }

    static func at(_ cursor: Int, in text: String, dialect: SQLDialect, names: SQLCompletion.Names) -> SQLParameterHint? {
        let units = Array(text.utf16)
        guard cursor >= 0, cursor <= units.count, !names.catalog.isEmpty,
            let words = SQLWords.words(in: Array(units[..<cursor]), dialect: dialect)
        else { return nil }
        var frames: [Frame] = []
        for (index, word) in words.enumerated() {
            let last = frames.count - 1
            if word.isMark(";") {
                frames = []
            } else if word.isMark("(") || word.isMark("[") {
                if last >= 0 { frames[last].argument.append(word) }
                frames.append(Frame(isParenthesis: word.isMark("("), index: index))
            } else if word.isMark(")") || word.isMark("]") {
                if last >= 0 { frames.removeLast() }
            } else if last >= 0 {
                if word.isMark(",") {
                    if let name = frames[last].currentName { frames[last].named.append(name) }
                    frames[last].commas += 1
                    frames[last].argument = []
                } else {
                    frames[last].argument.append(word)
                }
            }
        }
        // The innermost whose arguments are known: `f(lower(x` is still in `f`.
        for frame in frames.reversed() where frame.isParenthesis {
            let routines = routines(calledBefore: frame.index, in: words, dialect: dialect, names: names)
            guard !routines.isEmpty else { continue }
            let overloads = routines.map { overload($0, frame) }
            return SQLParameterHint(
                open: words[frame.index].range.location, overloads: overloads.filter(\.fits) + overloads.filter { !$0.fits })
        }
        return dialect.callsHaveParentheses ? nil : bareCall(before: cursor, words, dialect: dialect, names: names)
    }

    /// The last `exec name 1, @b = 2` before the cursor, unless something else has begun after it.
    private static func bareCall(before cursor: Int, _ words: [SQLWord], dialect: SQLDialect, names: SQLCompletion.Names) -> SQLParameterHint? {
        guard let call = words.indices.last(where: { index in
            words[index].word.map(dialect.callWords.contains) == true && (index == 0 || !words[index - 1].isMark("."))
        }) else { return nil }
        var index = call + 1
        func isMark(_ mark: Character, at index: Int) -> Bool { index < words.count && words[index].isMark(mark) }
        // `exec @result = name`.
        if index < words.count, case .variable = words[index].kind, isMark("=", at: index + 1) { index += 2 }
        guard index < words.count, words[index].name != nil else { return nil }
        while isMark(".", at: index + 1), index + 2 < words.count, words[index + 2].name != nil { index += 2 }
        let end = NSMaxRange(words[index].range)
        // Until there is a space, it is the name that is written.
        guard end < cursor else { return nil }
        var frame = Frame(isParenthesis: false, index: index)
        for place in words.indices.dropFirst(index + 1) {
            let word = words[place]
            // Such as `select`, which needs no semicolon before it. A variable can have any name.
            if word.isMark(";") || word.isMark("(") { return nil }
            if let bare = word.word, !valueWords.contains(bare), dialect.keywords.contains(bare) || bare == dialect.batchSeparator {
                return nil
            }
            if word.isMark(",") {
                if let name = frame.currentName { frame.named.append(name) }
                frame.commas += 1
                frame.argument = []
            } else {
                frame.argument.append(word)
            }
        }
        let overloads = routines(calledBefore: index + 1, in: words, dialect: dialect, names: names, kind: .procedure).map { overload($0, frame) }
        return overloads.isEmpty ? nil : SQLParameterHint(open: end, overloads: overloads.filter(\.fits) + overloads.filter { !$0.fits })
    }

    /// The reserved words that an argument without parentheses can be.
    private static let valueWords: Set<String> = ["null", "default"]

    /// The routines with the name written before a parenthesis.
    private static func routines(
        calledBefore index: Int, in words: [SQLWord], dialect: SQLDialect, names: SQLCompletion.Names, kind asked: CatalogObject.Kind? = nil
    ) -> [CatalogNode] {
        guard index > 0, let name = words[index - 1].name else { return [] }
        if let word = words[index - 1].word, dialect.keywords.contains(word) { return [] }
        var start = index - 1
        var owner: String?
        while start >= 2, words[start - 1].isMark("."), let next = words[start - 2].name {
            if owner == nil { owner = next }
            start -= 2
        }
        let before = start > 0 ? words[start - 1].word : nil
        // `create function f(`, `insert into f (`: nothing is called.
        if ["function", "procedure", "routine", "into", "table", "view", "exists"].contains(before) { return [] }
        let kind = asked ?? (before == "call" ? .procedure : .function)
        func same(_ one: String, _ other: String) -> Bool { one.caseInsensitiveCompare(other) == .orderedSame }
        func find(_ nodes: [CatalogNode]) -> [CatalogNode] {
            nodes.filter { $0.kind == kind.rawValue && $0.parameters != nil && same($0.name, name) }
        }
        guard names.hasSchemas else {
            if let owner, let database = names.database, !same(owner, database) { return [] }
            return find(names.catalog)
        }
        if let owner { return names.catalog.first { same($0.name, owner) }.map { find($0.children) } ?? [] }
        return names.schemas.lazy.map { find($0.children) }.first { !$0.isEmpty } ?? []
    }

    private static func overload(_ routine: CatalogNode, _ frame: Frame) -> Overload {
        let parameters = routine.parameters ?? []
        func place(of name: String) -> Int? { parameters.firstIndex { $0.name?.lowercased() == name } }
        let takesMore = parameters.last?.isVariadic == true
        let named = frame.named + [frame.currentName].compactMap { $0 }
        let count = frame.isEmpty ? 0 : frame.commas + 1
        let fits = (count <= parameters.count || takesMore) && named.allSatisfy { place(of: $0) != nil }
        let current: Int? =
            if let name = frame.currentName {
                place(of: name)
            } else if frame.commas < parameters.count {
                frame.commas
            } else {
                takesMore ? parameters.count - 1 : nil
            }
        return Overload(routine: routine, current: current, fits: fits)
    }

    // MARK: Writing

    /// A default longer than this is cut.
    private static let longestDefault = 24

    /// The argument being written as `offset integer`, and its place as `3 of
    /// 3`: those of the first overload that fits. When others that fit say
    /// something else, the place ends in how many, as in `1 of 3, +1 more`.
    var current: (parameter: String?, place: String) {
        var written: [(parameter: String, place: String)] = []
        for overload in overloads where overload.fits {
            guard let index = overload.current, let parameters = overload.routine.parameters else { continue }
            let one = (Self.nameAndType(parameters[index]), "\(index + 1) of \(parameters.count)")
            if !written.contains(where: { $0 == one }) { written.append(one) }
        }
        if let first = written.first {
            return (first.parameter, first.place + (written.count > 1 ? ", +\(written.count - 1) more" : ""))
        }
        // More than it takes, or a name it does not have.
        let count = overloads.first?.routine.parameters?.count ?? 0
        return (nil, count == 0 ? "no parameters" : count == 1 ? "1 parameter" : "\(count) parameters")
    }

    private static func nameAndType(_ parameter: RoutineParameter) -> String {
        [parameter.mode, parameter.name, parameter.type].compactMap { $0 }.joined(separator: " ") + (parameter.isVariadic ? "…" : "")
    }

    /// `customer uuid`, and `[limit integer = 50]` for one that may be left out.
    static func text(_ parameter: RoutineParameter) -> String {
        let text = nameAndType(parameter)
        guard let value = parameter.defaultValue else { return text }
        let line = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "[\(text) = \(line.count > longestDefault ? line.prefix(longestDefault - 1) + "…" : line)]"
    }
}
