import DatabaseDriver
import Foundation
import UniformTypeIdentifiers

/// A result written out as a file: CSV or JSON.
enum ResultExport: String, CaseIterable {
    case csv
    case json

    var title: String {
        switch self {
        case .csv: "CSV"
        case .json: "JSON"
        }
    }

    func text(_ result: QueryResult) -> String {
        switch self {
        case .csv: Self.csv(result)
        case .json: Self.json(result)
        }
    }

    /// RFC 4180: a header line, CRLF between lines, fields quoted when they
    /// hold a comma, a quote or a line break. NULL is an empty field.
    static func csv(_ result: QueryResult) -> String {
        func field(_ value: String?) -> String {
            guard let value else { return "" }
            guard value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let lines = [result.columns.map { field($0.name) }] + result.rows.map { $0.map(field) }
        return lines.map { $0.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    /// An array of objects, one per row, keys in column order. Numbers,
    /// booleans and JSON documents keep their kind; NULL is null; the rest
    /// are strings. A repeated column name gets `_2`, `_3` after it.
    static func json(_ result: QueryResult) -> String {
        var seen: [String: Int] = [:]
        let keys = result.columns.map { column -> String in
            seen[column.name, default: 0] += 1
            let count = seen[column.name]!
            return string(count == 1 ? column.name : "\(column.name)_\(count)")
        }
        let kinds = result.columns.map { CatalogIcon.valueKind($0.typeName) }
        let types = result.columns.map { $0.typeName.lowercased() }
        let objects = result.rows.map { row in
            let fields = row.indices.filter { keys.indices.contains($0) }.map { index in
                "    " + keys[index] + ": " + value(row[index], kind: kinds[index], type: types[index])
            }
            return fields.isEmpty ? "  {}" : "  {\n" + fields.joined(separator: ",\n") + "\n  }"
        }
        return objects.isEmpty ? "[]\n" : "[\n" + objects.joined(separator: ",\n") + "\n]\n"
    }

    private static func value(_ value: String?, kind: CatalogIcon.ValueKind, type: String) -> String {
        guard let value else { return "null" }
        switch kind {
        case .number where isJSONNumber(value):
            return value
        case .boolean where ["t", "true"].contains(value.lowercased()):
            return "true"
        case .boolean where ["f", "false"].contains(value.lowercased()):
            return "false"
        case .document where !type.contains("xml") && isJSON(value):
            return value
        default:
            return string(value)
        }
    }

    private static func isJSONNumber(_ text: String) -> Bool {
        text.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
    }

    private static func isJSON(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil
    }

    private static func string(_ text: String) -> String {
        let data = (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
    }
}

extension QueryText {
    /// JSON laid out two spaces to a level, keys left in their order. Text
    /// that is not JSON comes back as it was.
    static func prettyJSON(_ text: String) -> String {
        guard (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil else {
            return text
        }
        var out = ""
        var depth = 0
        var inString = false
        var escaped = false
        var pendingOpen = false
        func newline() { out += "\n" + String(repeating: "  ", count: depth) }
        for character in text {
            if inString {
                out.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            if character.isWhitespace { continue }
            if pendingOpen {
                pendingOpen = false
                if character == "}" || character == "]" {
                    depth -= 1
                    out.append(character)
                    continue
                }
                newline()
            }
            switch character {
            case "{", "[":
                out.append(character)
                depth += 1
                pendingOpen = true
            case "}", "]":
                depth -= 1
                newline()
                out.append(character)
            case ",":
                out.append(character)
                newline()
            case ":":
                out += ": "
            case "\"":
                inString = true
                out.append(character)
            default:
                out.append(character)
            }
        }
        return out
    }
}

extension ResultExport {
    var contentType: UTType {
        switch self {
        case .csv: .commaSeparatedText
        case .json: .json
        }
    }
}
