import Foundation
import Markdown

/// Claude's messages as the Markdown blocks they are written in, read by
/// Swift Markdown (CommonMark with GitHub's tables, task lists and
/// strikethrough) and put in a shape the review tab draws.
public indirect enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: [MarkdownRun])
    case paragraph([MarkdownRun])
    /// Each item's blocks, and its checkbox for a task list.
    case list(items: [MarkdownItem], start: Int?)
    case code(language: String?, text: String)
    case table(header: [[MarkdownRun]], rows: [[[MarkdownRun]]], alignments: [MarkdownAlignment])
    case quote([MarkdownBlock])
    case rule
    /// HTML, shown as written.
    case html(String)

    /// Text is kept as written: no curly quotes for straight ones, as
    /// Claude's prose is full of code.
    public static func parse(_ text: String) -> [MarkdownBlock] {
        Document(parsing: text, options: [.disableSmartOpts]).children.compactMap(block)
    }

    /// The text with no Markdown left, for places that cannot set it, such
    /// as a system notification. A code span keeps its edges as typographic
    /// quotes, so `main` reads ‘main’ and still stands out.
    public static func plainText(_ text: String) -> String {
        preview(text).map { run in
            run.isCode && !run.text.contains("\n") ? "‘\(run.text)’" : run.text
        }.joined()
    }

    /// The text in one flow, its inline styles kept and its blocks taken
    /// apart: for a preview of a few lines, where a table or code block has
    /// no room. A table's rows read `cell · cell`, an item `• item`.
    public static func preview(_ text: String) -> [MarkdownRun] {
        var runs: [MarkdownRun] = []
        func line(_ more: [MarkdownRun]) {
            guard !more.isEmpty else { return }
            if !runs.isEmpty { runs.append(MarkdownRun("\n")) }
            runs += more
        }
        func flatten(_ blocks: [MarkdownBlock], bullet: String? = nil) {
            for block in blocks {
                switch block {
                case .heading(_, let text), .paragraph(let text):
                    line((bullet.map { [MarkdownRun($0)] } ?? []) + text)
                case .list(let items, let start):
                    for (index, item) in items.enumerated() {
                        let mark = item.checked.map { $0 ? "☑ " : "☐ " } ?? start.map { "\($0 + index). " } ?? "• "
                        flatten(item.blocks, bullet: mark)
                    }
                case .code(_, let code):
                    line([MarkdownRun(code, isCode: true)])
                case .table(let header, let rows, _):
                    for row in [header] + rows {
                        var joined: [MarkdownRun] = []
                        for (index, cell) in row.enumerated() where !cell.isEmpty {
                            if index > 0, !joined.isEmpty { joined.append(MarkdownRun(" · ")) }
                            joined += cell
                        }
                        line(joined)
                    }
                case .quote(let inner):
                    flatten(inner, bullet: bullet)
                case .rule:
                    break
                case .html(let html):
                    line([MarkdownRun(html)])
                }
            }
        }
        flatten(parse(text))
        return runs
    }

    private static func block(_ markup: Markup) -> MarkdownBlock? {
        switch markup {
        case let heading as Heading:
            return .heading(level: heading.level, text: MarkdownRun.runs(heading))
        case let paragraph as Paragraph:
            return .paragraph(MarkdownRun.runs(paragraph))
        case let list as UnorderedList:
            return .list(items: list.listItems.map(MarkdownItem.init), start: nil)
        case let list as OrderedList:
            return .list(items: list.listItems.map(MarkdownItem.init), start: Int(list.startIndex))
        case let code as CodeBlock:
            let text = code.code.hasSuffix("\n") ? String(code.code.dropLast()) : code.code
            return .code(language: code.language.flatMap { $0.isEmpty ? nil : $0 }, text: text)
        case let table as Markdown.Table:
            let header: [[MarkdownRun]] = Array(table.head.cells.map { MarkdownRun.runs($0) })
            let rows: [[[MarkdownRun]]] = table.body.rows.map { row in
                var cells: [[MarkdownRun]] = Array(row.cells.map { MarkdownRun.runs($0) })
                // Every row as wide as the header.
                if cells.count < header.count { cells += Array(repeating: [], count: header.count - cells.count) }
                return Array(cells.prefix(header.count))
            }
            let alignments = (0..<header.count).map { column in
                column < table.columnAlignments.count ? MarkdownAlignment(table.columnAlignments[column]) : .leading
            }
            return .table(header: header, rows: rows, alignments: alignments)
        case let quote as BlockQuote:
            return .quote(quote.children.compactMap(block))
        case is ThematicBreak:
            return .rule
        case let html as HTMLBlock:
            return .html(html.rawHTML.trimmingCharacters(in: .newlines))
        default:
            return nil
        }
    }

    fileprivate static func blocks(_ markup: Markup) -> [MarkdownBlock] { markup.children.compactMap(block) }
}

/// One item of a list: its blocks, and whether it is a task done or not.
public struct MarkdownItem: Equatable, Sendable {
    public var blocks: [MarkdownBlock]
    /// Nil for an item that is no task.
    public var checked: Bool?

    public init(blocks: [MarkdownBlock], checked: Bool? = nil) {
        self.blocks = blocks
        self.checked = checked
    }

    init(_ item: ListItem) {
        blocks = MarkdownBlock.blocks(item)
        checked = item.checkbox.map { $0 == .checked }
    }
}

public enum MarkdownAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing

    init(_ alignment: Markdown.Table.ColumnAlignment?) {
        switch alignment {
        case .center: self = .center
        case .right: self = .trailing
        default: self = .leading
        }
    }
}

/// A stretch of text inside a block, and how it is set.
public struct MarkdownRun: Equatable, Sendable {
    public var text: String
    public var isBold = false
    public var isItalic = false
    public var isCode = false
    public var isStruck = false
    public var link: String?

    public init(
        _ text: String, isBold: Bool = false, isItalic: Bool = false, isCode: Bool = false, isStruck: Bool = false,
        link: String? = nil
    ) {
        self.text = text
        self.isBold = isBold
        self.isItalic = isItalic
        self.isCode = isCode
        self.isStruck = isStruck
        self.link = link
    }

    /// The runs of a block's inline content, neighbors set alike joined.
    static func runs(_ markup: Markup) -> [MarkdownRun] {
        var runs: [MarkdownRun] = []
        func add(_ run: MarkdownRun) {
            if var last = runs.last, last.isSet(like: run) {
                last.text += run.text
                runs[runs.count - 1] = last
            } else {
                runs.append(run)
            }
        }
        func walk(_ node: Markup, _ style: MarkdownRun) {
            var style = style
            switch node {
            case let text as Markdown.Text:
                style.text = text.string
                add(style)
                return
            case let code as InlineCode:
                style.text = code.code
                style.isCode = true
                add(style)
                return
            case is SoftBreak:
                // Claude breaks lines on purpose: kept, not run together.
                style.text = "\n"
                add(style)
                return
            case is LineBreak:
                style.text = "\n"
                add(style)
                return
            case let html as InlineHTML:
                style.text = html.rawHTML
                add(style)
                return
            case let symbol as SymbolLink:
                style.text = symbol.destination ?? ""
                style.isCode = true
                add(style)
                return
            case is Strong: style.isBold = true
            case is Emphasis: style.isItalic = true
            case is Strikethrough: style.isStruck = true
            case let link as Markdown.Link: style.link = link.destination
            case let image as Markdown.Image: style.link = image.source
            default: break
            }
            for child in node.children { walk(child, style) }
        }
        for child in markup.children { walk(child, MarkdownRun("")) }
        return runs
    }

    private func isSet(like other: MarkdownRun) -> Bool {
        isBold == other.isBold && isItalic == other.isItalic && isCode == other.isCode && isStruck == other.isStruck
            && link == other.link
    }
}
