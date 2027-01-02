import DatabaseDriver
import Foundation

/// `DELIMITER`, a command of the `mysql` client and not of the server: it says what ends a
/// statement from there on, so that one can have semicolons in it.
enum MySQLDelimiter {
    /// The statement with what ends it, for the `mysql` client to load. One it would end too early, at a semicolon of
    /// its own, or too late, as a comment hides what ends it, gets another delimiter on a line of its own.
    static func ended(_ statement: String) -> String {
        guard statement.contains(where: { ";#".contains($0) }) || statement.contains("--") else { return statement + ";\n" }
        var delimiter = ";;"
        while statement.contains(delimiter) { delimiter += ";" }
        return "DELIMITER \(delimiter)\n\(statement)\n\(delimiter)\nDELIMITER ;\n"
    }

    /// The script as the server takes it: spaces for each `DELIMITER` line, and a semicolon for each delimiter one
    /// names. Everything else stays where it was, so an error's position still fits the script.
    static func removed(from sql: String, dialect: SQLDialect) -> String {
        guard sql.range(of: "delimiter", options: .caseInsensitive) != nil else { return sql }
        let (semicolon, space) = (UInt16(0x3B), UInt16(0x20))
        var units = Array(sql.utf16)
        var isCode = Array(repeating: true, count: units.count)
        var isComment = Array(repeating: false, count: units.count)
        for token in SQLTokenizer.tokens(in: units, dialect: dialect) where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) {
                isCode[index] = false
                isComment[index] = token.kind == .comment
            }
        }

        let command = Array("delimiter".utf16)
        var delimiter = [semicolon]
        // Only there is it the command: a column can have that name.
        var startsStatement = true
        var index = 0
        while index < units.count {
            guard isCode[index] else {
                if !isComment[index] { startsStatement = false }
                index += 1
                continue
            }
            if startsStatement, units[index...].prefix(command.count).map({ $0 | 0x20 }) == command {
                let end = units[index...].firstIndex { $0 == 10 || $0 == 13 } ?? units.count
                let rest = units[(index + command.count)..<end]
                if let first = rest.first, first == space || first == 9,
                    let named = rest.split(whereSeparator: { $0 == space || $0 == 9 }).first {
                    delimiter = Array(named)
                    for place in index..<end { units[place] = space }
                    index = end
                    continue
                }
            }
            if units[index...].starts(with: delimiter) {
                let end = index + delimiter.count
                for place in index..<end { units[place] = space }
                units[index] = semicolon
                startsStatement = true
                index = end
                continue
            }
            if !SQLScript.isSpace(units[index]) { startsStatement = false }
            index += 1
        }
        return String(decoding: units, as: UTF16.self)
    }
}
