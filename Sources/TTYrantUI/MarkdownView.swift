import AppKit
import SwiftUI
import TTYrantKit

/// Markdown drawn as such, in the app's fonts and the theme's ink: what
/// Claude writes at the end of a turn.
struct MarkdownView: View {
    let text: String
    let font: NSFont
    let codeFont: NSFont

    var body: some View {
        MarkdownBlocksView(blocks: MarkdownBlock.parse(text), font: font, codeFont: codeFont)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let font: NSFont
    let codeFont: NSFont

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
    }

    @ViewBuilder
    private func view(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let runs):
            text(runs)
                .font(Font(NSFont.systemFont(ofSize: font.pointSize + CGFloat(max(0, 4 - level)) * 2, weight: .semibold) as CTFont))
                .foregroundStyle(Color.ink(0.95))
                .padding(.top, 4)
        case .paragraph(let runs):
            text(runs).foregroundStyle(Color.ink(0.85))
        case .list(let items, let start):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        marker(item, number: start.map { $0 + index })
                        MarkdownBlocksView(blocks: item.blocks, font: font, codeFont: codeFont)
                    }
                }
            }
        case .code(_, let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(Font(codeFont as CTFont))
                    .foregroundStyle(Color.ink(0.85))
                    .fixedSize()
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.ink(1, opacity: 0.05)))
        case .table(let header, let rows, let alignments):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { column, cell in
                            text(cell).fontWeight(.semibold).foregroundStyle(Color.ink(0.9))
                                .tableCell(alignments[column])
                        }
                    }
                    .background(Color.ink(1, opacity: 0.06))
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                                text(cell).foregroundStyle(Color.ink(0.85)).tableCell(alignments[column])
                            }
                        }
                        .background(Color.ink(1, opacity: index % 2 == 1 ? 0.025 : 0))
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.ink(1, opacity: 0.1)))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        case .quote(let blocks):
            MarkdownBlocksView(blocks: blocks, font: font, codeFont: codeFont)
                .foregroundStyle(Color.ink(0.65))
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(Color.ink(1, opacity: 0.2)).frame(width: 2) }
        case .rule:
            Rectangle().fill(Color.ink(1, opacity: 0.12)).frame(height: 1)
        case .html(let html):
            Text(html).font(Font(codeFont as CTFont)).foregroundStyle(Color.ink(0.6))
        }
    }

    @ViewBuilder
    private func marker(_ item: MarkdownItem, number: Int?) -> some View {
        if let checked = item.checked {
            IconView(checked ? .checkboxChecked : .checkboxUnchecked)
                .foregroundStyle(checked ? DiffColors.added : Color.ink(0.5))
        } else {
            Text(number.map { "\($0)." } ?? "•")
                .monospacedDigit()
                .foregroundStyle(Color.ink(0.5))
                .frame(minWidth: 14, alignment: .trailing)
        }
    }

    private func text(_ runs: [MarkdownRun]) -> Text {
        MarkdownView.text(runs, font: font, codeFont: codeFont)
    }
}

/// Markdown in one flow for a preview: its bold, code and links set as
/// such, its tables and lists read as lines. A view of its own and equatable,
/// so the Markdown is parsed again only when the text, the font or the theme
/// changes, and not whenever the view around it is drawn.
struct MarkdownPreview: View, Equatable {
    let markdown: String
    /// Never changed once made, so `==` may read it from any thread.
    nonisolated(unsafe) let font: NSFont

    #if DEBUG
    /// How many previews have been built, for the tests.
    @MainActor static var built = 0
    #endif

    nonisolated static func == (one: Self, other: Self) -> Bool {
        one.markdown == other.markdown && one.font == other.font
    }

    var body: some View {
        #if DEBUG
        let _ = Self.built += 1
        #endif
        MarkdownView.text(
            MarkdownBlock.preview(markdown), font: font,
            codeFont: .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular))
    }
}

extension MarkdownView {
    /// A block's runs, each set as Markdown asked.
    static func text(_ runs: [MarkdownRun], font: NSFont, codeFont: NSFont) -> Text {
        var styled = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            if run.isCode {
                piece.font = Font(codeFont as CTFont)
                piece.backgroundColor = Color.ink(1, opacity: 0.08)
            } else if run.isBold || run.isItalic {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if run.isBold { traits.insert(.bold) }
                if run.isItalic { traits.insert(.italic) }
                let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
                piece.font = Font((NSFont(descriptor: descriptor, size: font.pointSize) ?? font) as CTFont)
            }
            if run.isStruck { piece.strikethroughStyle = .single }
            if let link = run.link, let url = URL(string: link), url.scheme == "https" || url.scheme == "http" {
                piece.link = url
                piece.underlineStyle = .single
            }
            styled += piece
        }
        return Text(styled)
    }
}

private extension View {
    func tableCell(_ alignment: MarkdownAlignment) -> some View {
        let frame: Alignment =
            switch alignment {
            case .leading: .leading
            case .center: .center
            case .trailing: .trailing
            }
        return padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: frame)
    }
}
