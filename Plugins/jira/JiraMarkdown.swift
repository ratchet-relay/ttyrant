import Foundation
import Markdown
import PluginKit

/// Turns the Markdown of a comment the user wrote into Atlassian's document
/// format, which Jira takes comments in. The Markdown is read by the parser
/// the app shows comments with, so what is sent is what the user saw.
///
/// The format is stricter than Markdown about what may stand in what: a
/// quote or an item of a list takes paragraphs, lists and code, and a task
/// only text. What has no place where it stands is kept as paragraphs.
enum JiraMarkdown {
    /// The document of a comment. The parser calls itself once for each level
    /// of a quote in a quote, a list in a list or a mark in a mark, and a text
    /// can have thousands, which is more than a thread has room for. So this
    /// reads on a thread of its own with room for `mostMarks` levels.
    static func comment(_ markdown: String) async -> JSON {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: document(markdown)) }
            thread.stackSize = stack
            thread.start()
        }
    }

    /// On the thread it is called on, so only for what `comment` calls it with,
    /// or a text known not to be deep. A text that could be deeper than
    /// `mostMarks` levels is not read as Markdown, and goes as it was typed:
    /// reading one takes seconds, and tens of seconds from there on.
    static func document(_ markdown: String) -> JSON {
        let markdown = lines(markdown)
        guard levels(atMost: markdown) <= mostMarks else { return typed(markdown) }
        return read(markdown)
    }

    static let mostMarks = 20000
    /// Never all in use: only what is touched is memory. Measured to hold
    /// 120,000 levels in a build for debugging, which takes the most.
    private static let stack = 1 << 30
    /// How deep a list in a list is sent. Deeper ones go on in the last.
    private static let deepestList = 6

    /// No text is deeper than this says. A level takes a mark of its own: one
    /// before the words of a line for a quote or a list, or one anywhere for
    /// a mark or a link.
    private static func levels(atMost markdown: String) -> Int {
        let anywhere = Set("*_~[".unicodeScalars)
        let before = Set(">-+.)".unicodeScalars)
        let digits = Set("0123456789 \t".unicodeScalars)
        var count = 0
        var isBeforeWords = true
        for scalar in markdown.unicodeScalars {
            if scalar == "\n" {
                isBeforeWords = true
            } else if anywhere.contains(scalar) {
                count += 1
            } else if isBeforeWords, before.contains(scalar) {
                count += 1
            } else if !digits.contains(scalar) {
                isBeforeWords = false
            }
        }
        return count
    }

    private static func read(_ markdown: String) -> JSON {
        let content = blocks(Document(parsing: markdown, options: [.disableSmartOpts]).children, in: .document)
        // Jira takes no comment without anything in it.
        if content.isEmpty { return typed(markdown) }
        return ["type": "doc", "version": 1, "content": .array(content)]
    }

    /// The text as it is, a paragraph to each run of lines.
    private static func typed(_ markdown: String) -> JSON {
        var content: [JSON] = []
        for paragraph in markdown.split(separator: /\n\s*\n/) {
            var inside: [JSON] = []
            for line in paragraph.split(separator: "\n") {
                guard let line = text(line.trimmingCharacters(in: .whitespaces), []) else { continue }
                if !inside.isEmpty { inside.append(["type": "hardBreak"]) }
                inside.append(line)
            }
            content += paragraphs(inside)
        }
        return ["type": "doc", "version": 1, "content": .array(content)]
    }

    /// With every end of a line as the one Markdown knows. A text view ends
    /// a line within a paragraph with a line separator.
    private static func lines(_ text: String) -> String {
        var text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n\n")
        for end in ["\r", "\u{2028}", "\u{0085}", "\u{000B}", "\u{000C}"] { text = text.replacingOccurrences(of: end, with: "\n") }
        return text
    }

    // MARK: Blocks

    /// Where blocks stand, which says what they may be.
    private enum Place: Equatable {
        case document
        /// A quote or an item of a list: paragraphs, lists and code. With how many lists it is in.
        case inside(lists: Int)

        var lists: Int {
            if case .inside(let lists) = self { lists } else { 0 }
        }
    }

    private static func blocks(_ markup: some Sequence<Markup>, in place: Place) -> [JSON] {
        markup.flatMap { block($0, in: place) }
    }

    private static func block(_ markup: Markup, in place: Place) -> [JSON] {
        switch markup {
        case let paragraph as Paragraph:
            return paragraphs(inline(paragraph.children))
        case let heading as Heading:
            let content = inline(heading.children, place == .document ? [] : [mark("strong")])
            guard !content.isEmpty else { return [] }
            guard place == .document else { return [node("paragraph", content)] }
            return [["type": "heading", "attrs": ["level": .integer(min(max(heading.level, 1), 6))], "content": .array(content)]]
        case let quote as BlockQuote:
            let content = blocks(quote.children, in: .inside(lists: place.lists))
            guard !content.isEmpty else { return [] }
            // A quote in a quote is not one of its own.
            return place == .document ? [node("blockquote", content)] : content
        case let list as UnorderedList:
            return lists(Array(list.listItems), start: nil, in: place)
        case let list as OrderedList:
            return lists(Array(list.listItems), start: Int(list.startIndex), in: place)
        case let code as CodeBlock:
            var block: [String: JSON] = ["type": "codeBlock"]
            // Of what follows the marks, the first word names the language.
            let language = (code.language ?? "").prefix { $0.isLetter || $0.isNumber || "_+#.-".contains($0) }
            if !language.isEmpty { block["attrs"] = ["language": .string(String(language))] }
            let lines = code.code.hasSuffix("\n") ? String(code.code.dropLast()) : code.code
            if let text = text(lines, []) { block["content"] = [text] }
            return [.object(block)]
        case is ThematicBreak:
            return place == .document ? [["type": "rule"]] : paragraphs([text("---", [])].compactMap { $0 })
        case let table as Markdown.Table:
            guard place == .document else {
                // A row to a paragraph.
                return rows(of: table).flatMap { row in
                    paragraphs(Array(row.map { inline($0.children) }.filter { !$0.isEmpty }.joined(separator: [text(" | ", [])].compactMap { $0 })))
                }
            }
            return [self.table(table)]
        case let html as HTMLBlock:
            return paragraphs([text(html.rawHTML.trimmingCharacters(in: .whitespacesAndNewlines), [])].compactMap { $0 })
        default:
            // Of a block that is not known, what is in it.
            let inside = blocks(markup.children, in: place)
            return inside.isEmpty ? paragraphs(inline(markup.children)) : inside
        }
    }

    private static func paragraphs(_ content: [JSON]) -> [JSON] { content.isEmpty ? [] : [node("paragraph", content)] }

    /// A list, in as many as it takes: tasks are a list of their own in the
    /// format, and only where a document's blocks stand.
    private static func lists(_ items: [ListItem], start: Int?, in place: Place) -> [JSON] {
        var found: [JSON] = []
        var index = 0
        while index < items.count {
            let isTasks = items[index].checkbox != nil && place == .document
            var run: [ListItem] = []
            while index < items.count, (items[index].checkbox != nil && place == .document) == isTasks {
                run.append(items[index])
                index += 1
            }
            if isTasks {
                found += tasks(run)
            } else {
                let items = run.flatMap { item($0, lists: place.lists + 1) }
                var list: [String: JSON] = ["type": start == nil ? "bulletList" : "orderedList", "content": .array(items)]
                let first = (start ?? 1) + index - run.count
                if start != nil, first != 1 { list["attrs"] = ["order": .integer(first)] }
                found.append(.object(list))
            }
        }
        return found
    }

    /// An item, and after it those of the lists in it that are too deep to be lists of their own.
    private static func item(_ item: ListItem, lists: Int) -> [JSON] {
        var after: [JSON] = []
        var content: [JSON] = []
        for child in item.children {
            let found = block(child, in: .inside(lists: lists))
            if lists >= deepestList, child is ListItemContainer {
                after += found.flatMap { list -> [JSON] in
                    if case .array(let items)? = list["content"] { items } else { [] }
                }
            } else {
                content += found
            }
        }
        // A task that cannot be one here keeps its box as text.
        if let checkbox = item.checkbox, let box = text(checkbox == .checked ? "[x] " : "[ ] ", []) {
            if case .object(var first)? = content.first, first["type"] == "paragraph", case .array(let inside)? = first["content"] {
                first["content"] = .array([box] + inside)
                content[0] = .object(first)
            } else {
                content.insert(node("paragraph", [box]), at: 0)
            }
        }
        // An item begins with a paragraph or code, also when it has neither.
        if !["paragraph", "codeBlock"].contains(content.first?["type"]?.text ?? "") { content.insert(node("paragraph", []), at: 0) }
        return [node("listItem", content)] + after
    }

    /// A task has only text in it, and a name of its own in the document. The
    /// tasks under one are a list beside it, as Jira writes them itself.
    private static func tasks(_ items: [ListItem], lists: Int = 1) -> [JSON] {
        var content: [JSON] = []
        for item in items {
            var line: [JSON] = []
            var under: [JSON] = []
            for child in item.children {
                if let list = child as? UnorderedList, list.listItems.contains(where: { $0.checkbox != nil }) {
                    let deeper = tasks(Array(list.listItems), lists: lists + 1)
                    // Too deep to be a list of their own, they go on in this one.
                    under += lists < deepestList ? deeper : deeper.flatMap { list -> [JSON] in
                        if case .array(let items)? = list["content"] { items } else { [] }
                    }
                    continue
                }
                // What a task cannot hold as it is, in the words it was typed in.
                let more =
                    child is Paragraph
                    ? inline(child.children) : [text(child.format().trimmingCharacters(in: .whitespacesAndNewlines), [])].compactMap { $0 }
                if !line.isEmpty, !more.isEmpty { line.append(["type": "hardBreak"]) }
                line += more
            }
            let attrs: JSON = ["localId": .string(UUID().uuidString), "state": item.checkbox == .checked ? "DONE" : "TODO"]
            content.append(["type": "taskItem", "attrs": attrs, "content": .array(line)])
            content += under
        }
        guard !content.isEmpty else { return [] }
        return [["type": "taskList", "attrs": ["localId": .string(UUID().uuidString)], "content": .array(content)]]
    }

    private static func rows(of table: Markdown.Table) -> [[Markdown.Table.Cell]] {
        [Array(table.head.cells)] + table.body.rows.map { Array($0.cells) }
    }

    private static func table(_ table: Markdown.Table) -> JSON {
        let rows = rows(of: table).enumerated().map { index, cells in
            node("tableRow", cells.map { node(index == 0 ? "tableHeader" : "tableCell", [node("paragraph", inline($0.children))]) })
        }
        return node("table", rows)
    }

    private static func node(_ type: String, _ content: [JSON]) -> JSON {
        ["type": .string(type), "content": .array(content)]
    }

    // MARK: In a line

    private static func mark(_ type: String) -> JSON { ["type": .string(type)] }

    /// A text with its marks; nil for an empty one, which the format does not allow.
    private static func text(_ text: String, _ marks: [JSON]) -> JSON? {
        guard !text.isEmpty else { return nil }
        var node: [String: JSON] = ["type": "text", "text": .string(text)]
        if !marks.isEmpty { node["marks"] = .array(marks) }
        return .object(node)
    }

    private static func inline(_ markup: some Sequence<Markup>, _ marks: [JSON] = []) -> [JSON] {
        var nodes: [JSON] = []
        func add(_ type: String, _ inside: Markup) {
            nodes += inline(inside.children, marks.contains(mark(type)) ? marks : marks + [mark(type)])
        }
        /// Code takes no mark but a link.
        func code(_ code: String) {
            if let node = text(code, marks.filter { $0["type"] == "link" } + [mark("code")]) { nodes.append(node) }
        }
        for child in markup {
            switch child {
            case let plain as Markdown.Text: nodes += addresses(in: plain.string, marks)
            case let emphasis as Emphasis: add("em", emphasis)
            case let strong as Strong: add("strong", strong)
            case let strike as Strikethrough: add("strike", strike)
            case let inlineCode as InlineCode: code(inlineCode.code)
            case let symbol as SymbolLink: code(symbol.destination ?? "")
            case is SoftBreak, is LineBreak:
                // A line the user ended is one in Jira too.
                if !nodes.isEmpty { nodes.append(["type": "hardBreak"]) }
            case let link as Markdown.Link:
                if let address = address(link.destination ?? "") {
                    let inside = inline(link.children, marks + [self.link(address)])
                    nodes += inside.isEmpty ? [text(address, marks + [self.link(address)])].compactMap { $0 } : inside
                } else {
                    // Not one that may be followed, so as it was typed.
                    nodes += [text("[", marks)].compactMap { $0 } + inline(link.children, marks)
                    nodes += [text("](\(link.destination ?? ""))", marks)].compactMap { $0 }
                }
            case let image as Markdown.Image:
                // A picture cannot be sent with a comment: its words lead to it.
                let words = image.plainText.isEmpty ? (image.source ?? "") : image.plainText
                let marks = address(image.source ?? "").map { marks + [self.link($0)] } ?? marks
                if let node = text(words, marks) { nodes.append(node) }
            case let html as InlineHTML:
                if let node = text(html.rawHTML, marks) { nodes.append(node) }
            default: nodes += inline(child.children, marks)
            }
        }
        // A break that ends the line says nothing.
        while nodes.last?["type"] == "hardBreak" { nodes.removeLast() }
        return nodes
    }

    /// A text with the addresses in it as links, which Jira does not make of them itself.
    private static func addresses(in plain: String, _ marks: [JSON]) -> [JSON] {
        guard !marks.contains(where: { $0["type"] == "link" }) else { return [text(plain, marks)].compactMap { $0 } }
        var nodes: [JSON] = []
        var rest = plain[...]
        while let found = rest.firstMatch(of: /https?:\/\/[^\s<>]+/) {
            var end = found.range.upperBound
            // What ends a sentence is not of the address.
            while end > found.range.lowerBound, ".,;:!?)\"'".contains(rest[rest.index(before: end)]) { end = rest.index(before: end) }
            // Not in the middle of a word.
            let before = found.range.lowerBound > plain.startIndex ? plain[plain.index(before: found.range.lowerBound)] : " "
            guard !before.isLetter, !before.isNumber, let address = address(String(rest[found.range.lowerBound..<end])) else {
                nodes += [text(String(rest[..<found.range.upperBound]), marks)].compactMap { $0 }
                rest = rest[found.range.upperBound...]
                continue
            }
            nodes += [text(String(rest[..<found.range.lowerBound]), marks), text(address, marks + [link(address)])].compactMap { $0 }
            rest = rest[end...]
        }
        return nodes + [text(String(rest), marks)].compactMap { $0 }
    }

    private static func link(_ address: String) -> JSON { ["type": "link", "attrs": ["href": .string(address)]] }

    /// An address a link may lead to; nil for any other, such as one that runs a script.
    private static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme),
            url.host() != nil || scheme == "mailto", !text.contains(where: \.isWhitespace)
        else { return nil }
        return text
    }
}
