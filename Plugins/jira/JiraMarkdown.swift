import Foundation
import PluginKit

/// Turns the Markdown of a comment the user wrote into Atlassian's document
/// format, which Jira takes comments in. It knows paragraphs, headings,
/// lists of one level, tasks, quotes, code and the usual marks in a line. What it
/// does not know stays as the user typed it.
enum JiraMarkdown {
    static func document(_ markdown: String) -> JSON {
        var content = blocks(markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        // Jira takes no comment without anything in it.
        if content.isEmpty, let all = text(markdown, []) { content = [node("paragraph", [all])] }
        return ["type": "doc", "version": 1, "content": .array(content)]
    }

    // MARK: Blocks

    private static func blocks(_ lines: [String]) -> [JSON] {
        var found: [JSON] = []
        var paragraph: [String] = []
        func endParagraph() {
            var content: [JSON] = []
            for (index, line) in paragraph.enumerated() {
                // A line the user ended is one in Jira too.
                if index > 0, !content.isEmpty { content.append(["type": "hardBreak"]) }
                content += inline(line.trimmingCharacters(in: .whitespaces))
            }
            if !content.isEmpty { found.append(node("paragraph", content)) }
            paragraph = []
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1
            if trimmed.isEmpty {
                endParagraph()
            } else if let fence = trimmed.wholeMatch(of: /(```+|~~~+)\s*([A-Za-z0-9_+#.-]*)\s*/) {
                endParagraph()
                var code: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence.1) {
                    code.append(lines[index])
                    index += 1
                }
                // Past the line that ends it, when there is one.
                index += 1
                var block: [String: JSON] = ["type": "codeBlock"]
                if !fence.2.isEmpty { block["attrs"] = ["language": .string(String(fence.2))] }
                if let text = text(code.joined(separator: "\n"), []) { block["content"] = [text] }
                found.append(.object(block))
            } else if let heading = trimmed.wholeMatch(of: /(#{1,6})\s+(.*?)(?:\s+#+)?/) {
                endParagraph()
                let content = inline(String(heading.2))
                guard !content.isEmpty else { continue }
                found.append(["type": "heading", "attrs": ["level": .integer(heading.1.count)], "content": .array(content)])
            } else if trimmed.wholeMatch(of: /(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,}/) != nil {
                endParagraph()
                found.append(["type": "rule"])
            } else if trimmed.hasPrefix(">") {
                endParagraph()
                var quoted: [String] = []
                index -= 1
                while index < lines.count, let inside = lines[index].wholeMatch(of: /\s*> ?(.*)/) {
                    quoted.append(String(inside.1))
                    index += 1
                }
                let content = blocks(quoted)
                if !content.isEmpty { found.append(node("blockquote", content)) }
            } else if let first = item(trimmed) {
                endParagraph()
                var items: [JSON] = []
                index -= 1
                while index < lines.count, let next = item(lines[index].trimmingCharacters(in: .whitespaces)),
                    next.list == first.list
                {
                    let content = inline(next.text)
                    index += 1
                    guard !content.isEmpty else { continue }
                    if let isDone = next.isDone {
                        // A task has its text in itself, and a name of its own in the document.
                        let attrs: JSON = ["localId": .string(UUID().uuidString), "state": isDone ? "DONE" : "TODO"]
                        items.append(["type": "taskItem", "attrs": attrs, "content": .array(content)])
                    } else {
                        items.append(node("listItem", [node("paragraph", content)]))
                    }
                }
                guard !items.isEmpty else { continue }
                if first.list == "taskList" {
                    found.append(["type": "taskList", "attrs": ["localId": .string(UUID().uuidString)], "content": .array(items)])
                } else {
                    found.append(node(first.list, items))
                }
            } else {
                paragraph.append(line)
            }
        }
        endParagraph()
        return found
    }

    /// What a line of a list says, without its marker, the kind of list it
    /// is of, and for a task whether it is done.
    private static func item(_ line: String) -> (list: String, isDone: Bool?, text: String)? {
        if let task = line.wholeMatch(of: /[-*+]\s+\[([ xX])\]\s+(.*)/) { return ("taskList", task.1 != " ", String(task.2)) }
        if let bullet = line.wholeMatch(of: /[-*+]\s+(.*)/) { return ("bulletList", nil, String(bullet.1)) }
        if let numbered = line.wholeMatch(of: /[0-9]{1,9}[.)]\s+(.*)/) { return ("orderedList", nil, String(numbered.1)) }
        return nil
    }

    private static func node(_ type: String, _ content: [JSON]) -> JSON {
        ["type": .string(type), "content": .array(content)]
    }

    // MARK: In a line

    /// A text with its marks; nil for an empty one, which the format does not allow.
    private static func text(_ text: String, _ marks: [JSON]) -> JSON? {
        guard !text.isEmpty else { return nil }
        var node: [String: JSON] = ["type": "text", "text": .string(text)]
        if !marks.isEmpty { node["marks"] = .array(marks) }
        return .object(node)
    }

    private static func inline(_ line: String, _ marks: [JSON] = []) -> [JSON] {
        let all = Array(line)
        var nodes: [JSON] = []
        var plain = ""
        func endPlain() {
            if let node = text(plain, marks) { nodes.append(node) }
            plain = ""
        }
        /// Where `mark` stands next, from `start` on.
        func next(_ mark: [Character], from start: Int) -> Int? {
            guard start + mark.count <= all.count else { return nil }
            return (start...(all.count - mark.count)).first { Array(all[$0..<($0 + mark.count)]) == mark && all[$0 - 1] != "\\" }
        }
        func isWord(_ index: Int) -> Bool { all.indices.contains(index) && (all[index].isLetter || all[index].isNumber) }
        let isLinked = marks.contains { $0["type"]?.text == "link" }

        var index = 0
        while index < all.count {
            let character = all[index]
            let rest = all[index...]
            // A sign that is to stay one.
            if character == "\\", index + 1 < all.count, all[index + 1].isPunctuation || all[index + 1].isSymbol {
                plain.append(all[index + 1])
                index += 2
                continue
            }
            if character == "`", let end = next(["`"], from: index + 1), end > index + 1 {
                endPlain()
                // Code takes no mark but a link.
                let kept = marks.filter { $0["type"]?.text == "link" } + [["type": "code"]]
                if let node = text(String(all[(index + 1)..<end]), kept) { nodes.append(node) }
                index = end + 1
                continue
            }
            var wasMarked = false
            for (mark, type) in [("**", "strong"), ("__", "strong"), ("~~", "strike"), ("*", "em"), ("_", "em")] {
                let mark = Array(mark)
                guard rest.starts(with: mark), var end = next(mark, from: index + mark.count + 1) else { continue }
                // Of a run of them, the last ones end it: the others end what is inside.
                while end + mark.count < all.count, all[end + mark.count] == mark[0] { end += 1 }
                // Not around a space, and an underscore not within a word, as in a name of code.
                guard !all[index + mark.count].isWhitespace, !all[end - 1].isWhitespace else { continue }
                if mark[0] == "_", isWord(index - 1) || isWord(end + mark.count) { continue }
                endPlain()
                let inside = String(all[(index + mark.count)..<end])
                nodes += inline(inside, marks.contains { $0["type"]?.text == type } ? marks : marks + [["type": .string(type)]])
                index = end + mark.count
                wasMarked = true
                break
            }
            if wasMarked { continue }
            if character == "[", !isLinked, let middle = next(["]", "("], from: index + 2), let end = next([")"], from: middle + 2),
                let address = address(String(all[(middle + 2)..<end]))
            {
                endPlain()
                nodes += inline(String(all[(index + 1)..<middle]), marks + [link(address)])
                index = end + 1
                continue
            }
            if !isLinked, !isWord(index - 1), rest.starts(with: "https://") || rest.starts(with: "http://") {
                var end = all[index...].firstIndex(where: \.isWhitespace) ?? all.count
                // What ends a sentence is not of the address.
                while end > index, ".,;:!?)\"'".contains(all[end - 1]) { end -= 1 }
                if let address = address(String(all[index..<end])) {
                    endPlain()
                    if let node = text(address, marks + [link(address)]) { nodes.append(node) }
                    index = end
                    continue
                }
            }
            plain.append(character)
            index += 1
        }
        endPlain()
        return nodes
    }

    private static func link(_ address: String) -> JSON { ["type": "link", "attrs": ["href": .string(address)]] }

    /// An address a link may lead to; nil for any other, such as one that runs a script.
    private static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme),
            !text.contains(where: \.isWhitespace)
        else { return nil }
        return text
    }
}
