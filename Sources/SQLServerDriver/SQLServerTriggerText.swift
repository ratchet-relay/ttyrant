import DatabaseDriver
import Foundation

/// The text of a trigger for a table's copy. A trigger mostly changes its own table by name, and with the name left as it is, the copy's
/// would change the original.
struct SQLServerTriggerText {
    var schema: String
    var table: String
    /// The one it is in: `database.schema.table` can be the table too.
    var database: String?
    /// The names of the table's columns.
    var columns: [String]
    /// Whether names that differ by case are not the same here.
    var isCaseSensitive: Bool

    private enum Item {
        case name(String, NSRange)
        case dot
        case string(String)
        case other
    }

    private func isSame(_ one: String, _ other: String) -> Bool { isCaseSensitive ? one == other : one.lowercased() == other.lowercased() }

    /// With `new` wherever it names the table. Nil where a name can be of something else, or is in a string that may be run.
    /// `quotesNames` is false for one made with QUOTED_IDENTIFIER off, where `"a"` is a string.
    func renamed(_ text: String, to new: String, quotesNames: Bool) -> String? {
        let items = items(of: text, quotesNames: quotesNames)
        func name(_ index: Int) -> String? { if items.indices.contains(index), case .name(let name, _) = items[index] { name } else { nil } }
        func isDot(_ index: Int) -> Bool { if items.indices.contains(index), case .dot = items[index] { true } else { false } }
        var found: [NSRange] = []
        for (index, item) in items.enumerated() {
            if case .string(let text) = item, mentions(text) { return nil }
            guard case .name(let own, let range) = item, isSame(own, table) else { continue }
            // What is before it, the nearest first; empty where it is left out, as in `database..table`.
            var before: [String] = [], place = index
            while isDot(place - 1) {
                if let part = name(place - 2) { (before, place) = (before + [part], place - 2) } else { (before, place) = (before + [""], place - 1) }
            }
            switch before.count {
            case 0:
                if isDot(index + 1) { if isSame(table, schema) { return nil } } else if columns.contains(where: { isSame($0, table) }) { return nil }
            case 1: guard isSame(before[0], schema) else { continue }
            case 2:
                guard before[0].isEmpty || isSame(before[0], schema), let database, before[1].lowercased() == database.lowercased() else { continue }
            default: continue
            }
            found.append(range)
        }
        let result = NSMutableString(string: text)
        for range in found.reversed() { result.replaceCharacters(in: range, with: SQLServerConnection.bracketed(new)) }
        return result as String
    }

    private func mentions(_ text: String) -> Bool {
        var rest = text[...]
        func isPart(_ character: Character?) -> Bool { character.map { $0.isLetter || $0.isNumber || "_@#$".contains($0) } ?? false }
        while let range = rest.range(of: table, options: isCaseSensitive ? [.literal] : [.caseInsensitive]) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            if !isPart(before), !isPart(range.upperBound == text.endIndex ? nil : text[range.upperBound]) { return true }
            rest = text[text.index(after: range.lowerBound)...]
        }
        return false
    }

    private func items(of text: String, quotesNames: Bool) -> [Item] {
        let units = Array(text.utf16)
        func written(_ range: Range<Int>) -> String { String(decoding: units[range], as: UTF16.self) }
        func isWord(_ unit: UInt16) -> Bool {
            unit > 127 || (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) || [0x5F, 0x40, 0x23, 0x24].contains(unit)
        }
        var items: [Item] = [], place = 0
        func addPlain(to end: Int) {
            while place < end {
                let start = place
                if isWord(units[place]) {
                    while place < end, isWord(units[place]) { place += 1 }
                    items.append(.name(written(start..<place), NSRange(location: start, length: place - start)))
                } else {
                    place += 1
                    if units[start] == 0x2E { items.append(.dot) } else if units[start] > 0x20 { items.append(.other) }
                }
            }
        }
        for token in SQLTokenizer.tokens(in: units, dialect: .sqlServer) {
            addPlain(to: token.range.location)
            let range = token.range.location..<NSMaxRange(token.range)
            switch token.kind {
            case .comment: break
            case .string: items.append(.string(written(range)))
            case .keyword, .typeName: items.append(.name(written(range), token.range))
            case .quotedIdentifier:
                let whole = written(range)
                guard whole.count >= 2 else { items.append(.other); break }
                let (inside, close) = (String(whole.dropFirst().dropLast()), whole.hasPrefix("[") ? "]" : "\"")
                let plain = inside.replacingOccurrences(of: close + close, with: close)
                items.append(close == "\"" && !quotesNames ? .string(plain) : .name(plain, token.range))
            case .number, .parameter: items.append(.other)
            }
            place = range.upperBound
        }
        addPlain(to: units.count)
        return items
    }
}
