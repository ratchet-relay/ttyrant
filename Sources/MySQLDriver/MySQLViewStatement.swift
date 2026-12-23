import DatabaseDriver
import Foundation

/// Takes apart what `SHOW CREATE VIEW` says, all of it on one line.
enum MySQLViewStatement {
    /// A bare word, and how many parentheses it is in.
    private struct Mark {
        var text: String
        var range: Range<String.Index>
        var depth: Int
    }

    /// The words that are in no string and no quoted name, in
    /// lower case. The server's own text has no comments.
    private static func marks(in sql: String) -> [Mark] {
        var found: [Mark] = []
        var (place, depth) = (sql.startIndex, 0)
        func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || "_$@".contains(character) }
        while place < sql.endIndex {
            let character = sql[place]
            let start = place
            place = sql.index(after: place)
            switch character {
            case "`", "'", "\"":
                // A doubled quote reads as one text after another: the same to skip.
                while place < sql.endIndex, sql[place] != character {
                    if sql[place] == "\\", character != "`" { place = sql.index(after: place) }
                    if place < sql.endIndex { place = sql.index(after: place) }
                }
                if place < sql.endIndex { place = sql.index(after: place) }
            case "(": depth += 1
            case ")": depth -= 1
            case _ where isWord(character):
                while place < sql.endIndex, isWord(sql[place]) { place = sql.index(after: place) }
                found.append(Mark(text: sql[start..<place].lowercased(), range: start..<place, depth: depth))
            default: break
            }
        }
        return found
    }

    /// Nil when it is not such a statement.
    static func definition(of created: String) -> ViewDefinition? {
        let verb = "CREATE "
        let all = marks(in: created)
        guard created.hasPrefix(verb), let view = all.firstIndex(where: { $0.text == "view" }),
            let start = all[view...].first(where: { $0.text == "as" && $0.depth == 0 })
        else { return nil }
        var end = created.endIndex
        var tail = ""
        let last = all.suffix(4)
        if last.map(\.text).first == "with", last.dropFirst(2).map(\.text) == ["check", "option"], let with = last.first,
            all.last?.range.upperBound == created.endIndex
        {
            end = with.range.lowerBound
            tail = String(created[end...])
        }
        let query = String(created[start.range.upperBound..<end])
        return ViewDefinition(
            head: verb + "OR REPLACE " + created[..<start.range.upperBound].dropFirst(verb.count),
            query: query.trimmingCharacters(in: .whitespaces), tail: tail)
    }
}
