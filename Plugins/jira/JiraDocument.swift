import Foundation
import PluginKit

/// Turns Atlassian's document format, which descriptions and comments come
/// in, into Markdown. Of a node it does not know, what is in it is kept.
enum JiraDocument {
    static func markdown(_ document: JSON) -> String {
        // Older tickets can have plain text.
        if let text = document.text { return escaped(text) }
        return blocks(document.children).trimmingCharacters(in: .newlines)
    }

    // MARK: Blocks

    private static func blocks(_ nodes: [JSON], tight: Bool = false) -> String {
        var parts: [String] = []
        var line: [JSON] = []
        func endLine() {
            let text = inline(line)
            if !text.isEmpty { parts.append(text) }
            line = []
        }
        for node in nodes {
            // Text can stand between blocks in nodes that are not known here.
            if isInline(node) {
                line.append(node)
            } else {
                endLine()
                let text = block(node)
                if !text.isEmpty { parts.append(text) }
            }
        }
        endLine()
        return parts.joined(separator: tight ? "\n" : "\n\n")
    }

    private static func block(_ node: JSON) -> String {
        switch node.type {
        case "paragraph": return lineStartEscaped(inline(node.children))
        case "heading":
            let level = min(max(node["attrs"]?["level"]?.integer ?? 1, 1), 6)
            return String(repeating: "#", count: level) + " " + inline(node.children).replacingOccurrences(of: "\\\n", with: " ")
        case "bulletList": return list(node) { _, _ in "- " }
        case "orderedList":
            let first = max(node["attrs"]?["order"]?.integer ?? 1, 0)
            return list(node) { index, _ in "\(first + index). " }
        case "taskList": return list(node) { _, item in item["attrs"]?["state"]?.text == "DONE" ? "- [x] " : "- [ ] " }
        case "decisionList": return list(node) { _, _ in "- " }
        case "blockquote", "panel": return quoted(blocks(node.children))
        case "codeBlock": return code(node)
        case "rule": return "---"
        case "table": return table(node)
        case "expand", "nestedExpand":
            let title = node["attrs"]?["title"]?.text ?? ""
            let inside = blocks(node.children)
            return title.isEmpty ? inside : "**\(escaped(title))**\n\n\(inside)"
        case "media": return media(node)
        case "blockCard", "embedCard": return card(node)
        default: return blocks(node.children)
        }
    }

    private static func list(_ list: JSON, _ marker: (Int, JSON) -> String) -> String {
        var lines: [String] = []
        var index = 0
        for item in list.children {
            // Jira puts a list of tasks in another beside its items, not in one of them.
            if item.type == list.type {
                lines.append(indented(block(item), by: 2, first: true))
                continue
            }
            let marker = marker(index, item)
            index += 1
            // A list in an item goes right under its text; two paragraphs have a line between them.
            let isTight = item.children.filter { $0.type == "paragraph" }.count < 2
            // The mark of a task is part of its text.
            let width = marker.hasPrefix("- ") ? 2 : marker.count
            lines.append(marker + indented(blocks(item.children, tight: isTight), by: width, first: false))
        }
        return lines.joined(separator: "\n")
    }

    private static func indented(_ text: String, by width: Int, first: Bool) -> String {
        let space = String(repeating: " ", count: width)
        return text.components(separatedBy: "\n").enumerated().map { index, line in
            line.isEmpty || (index == 0 && !first) ? line : space + line
        }.joined(separator: "\n")
    }

    private static func quoted(_ text: String) -> String {
        text.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
    }

    private static func code(_ node: JSON) -> String {
        let text = node.children.compactMap { $0["text"]?.text }.joined()
        let language = (node["attrs"]?["language"]?.text ?? "").filter { $0.isLetter || $0.isNumber || "+-#".contains($0) }
        let fence = String(repeating: "`", count: max(3, longestRun(of: "`", in: text) + 1))
        return "\(fence)\(language)\n\(text)\n\(fence)"
    }

    /// Markdown's tables have one line a cell and a row of headers, so what
    /// has more is put in one line, and a first row that is none gets an empty one.
    private static func table(_ node: JSON) -> String {
        let rows = node.children.map { row in
            row.children.map { cell in
                // A bar would end the cell, also in code.
                blocks(cell.children).replacingOccurrences(of: "\\\n", with: " ")
                    .split(whereSeparator: \.isNewline).joined(separator: " ").replacingOccurrences(of: "|", with: "\\|")
            }
        }
        guard let width = rows.map(\.count).max(), width > 0 else { return "" }
        func line(_ cells: [String]) -> String {
            "| " + (cells + Array(repeating: "", count: width - cells.count)).joined(separator: " | ") + " |"
        }
        let hasHeader = node.children.first?.children.allSatisfy { $0.type == "tableHeader" } == true
        let head = hasHeader ? rows[0] : []
        return ([line(head), line(Array(repeating: "---", count: width))] + rows.dropFirst(hasHeader ? 1 : 0).map(line))
            .joined(separator: "\n")
    }

    // MARK: Text

    private static let inlineTypes: Set<String> = [
        "text", "hardBreak", "mention", "emoji", "date", "status", "inlineCard", "mediaInline", "placeholder",
        "inlineExtension",
    ]

    private static func isInline(_ node: JSON) -> Bool { node.type.map(inlineTypes.contains) ?? false }

    private static func inline(_ nodes: [JSON]) -> String {
        var text = ""
        for (index, node) in nodes.enumerated() {
            switch node.type {
            case "text": text += marked(node)
            // One at the end breaks nothing, and would show as a backslash.
            case "hardBreak": if index < nodes.count - 1 { text += "\\\n" }
            case "mention":
                let name = node["attrs"]?["text"]?.text ?? "someone"
                text += escaped(name.hasPrefix("@") ? name : "@" + name)
            case "emoji": text += escaped(node["attrs"]?["text"]?.text ?? node["attrs"]?["shortName"]?.text ?? "")
            case "date": text += date(node)
            case "status": text += "**\(escaped(node["attrs"]?["text"]?.text ?? ""))**"
            case "inlineCard": text += card(node)
            case "mediaInline": text += media(node)
            default: text += inline(node.children)
            }
        }
        return text
    }

    private static func marked(_ node: JSON) -> String {
        let text = node["text"]?.text ?? ""
        guard case .array(let marks) = node["marks"] else { return escaped(text) }
        let types = Set(marks.compactMap(\.type))
        // The marks do not hold with a space on their inner side.
        let lead = text.prefix { $0.isWhitespace }
        let rest = text.dropFirst(lead.count)
        let tail = String(rest.reversed().prefix { $0.isWhitespace }.reversed())
        let core = String(rest.dropLast(tail.count))
        guard !core.isEmpty else { return text }

        var result = types.contains("code") ? codeSpan(core) : escaped(core)
        if types.contains("strike") { result = "~~\(result)~~" }
        if types.contains("em") { result = "*\(result)*" }
        if types.contains("strong") { result = "**\(result)**" }
        if let link = marks.first(where: { $0.type == "link" }), let address = link["attrs"]?["href"]?.text,
            let target = target(address)
        {
            result = "[\(result)](\(target))"
        }
        return lead + result + tail
    }

    private static func codeSpan(_ text: String) -> String {
        let text = text.replacingOccurrences(of: "\n", with: " ")
        let fence = String(repeating: "`", count: longestRun(of: "`", in: text) + 1)
        let space = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
        return fence + space + text + space + fence
    }

    private static func card(_ node: JSON) -> String {
        guard let address = node["attrs"]?["url"]?.text ?? node["attrs"]?["data"]?["url"]?.text else { return "" }
        guard let target = target(address) else { return escaped(address) }
        return "[\(escaped(address))](\(target))"
    }

    /// Only a page on the web: a ticket is written by others, and a link in
    /// it must not open anything else.
    private static func target(_ address: String) -> String? {
        guard let url = URL(string: address), ["https", "http", "mailto"].contains(url.scheme?.lowercased()) else { return nil }
        return url.absoluteString.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
    }

    /// The file is not fetched, only named.
    private static func media(_ node: JSON) -> String {
        let name = node["attrs"]?["alt"]?.text ?? ""
        return name.isEmpty ? "*Attachment*" : "*Attachment: \(escaped(name))*"
    }

    private static func date(_ node: JSON) -> String {
        let stamp = node["attrs"]?["timestamp"]
        guard let milliseconds = stamp?.text.flatMap(Double.init) ?? stamp?.integer.map(Double.init) else { return "" }
        // Midnight in UTC stands for the day.
        return Date(timeIntervalSince1970: milliseconds / 1000).formatted(.iso8601.year().month().day())
    }

    // MARK: Escaping

    /// Text that Markdown leaves as it is.
    private static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if #"\`*_[]<>~&"#.contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// Keeps a paragraph from starting as a heading or a list.
    private static func lineStartEscaped(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            if line.firstMatch(of: /^\s*(?:#{1,6}(?:\s|$)|[+=-])/) != nil {
                let start = line.firstIndex { !$0.isWhitespace }!
                return line[..<start] + "\\" + line[start...]
            }
            if let match = line.firstMatch(of: /^(\s*[0-9]{1,9})([.)])(?=\s|$)/) {
                return match.1 + "\\" + line[match.2.startIndex...]
            }
            return line
        }.joined(separator: "\n")
    }

    private static func longestRun(of character: Character, in text: String) -> Int {
        var (longest, run) = (0, 0)
        for each in text {
            run = each == character ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest
    }
}

extension JSON {
    fileprivate var type: String? { self["type"]?.text }

    fileprivate var children: [JSON] {
        guard case .array(let nodes) = self["content"] else { return [] }
        return nodes
    }
}
