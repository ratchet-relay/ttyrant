import AppKit
import SwiftUI
import TTYrantKit

/// How tall the lines of diffs are when drawn by a `DiffLineRow` that wraps,
/// worked out without drawing them. A review leaves this much room for the
/// lines it has not made, so it has to be exact.
@MainActor
final class DiffHeights {
    /// One file's lines at one width.
    struct Lines {
        /// Where each line starts, from the first one's top; at the end, where the last one ends.
        let tops: [CGFloat]
        /// The room each of the two line numbers takes.
        let numberWidth: CGFloat

        func height(_ range: Range<Int>) -> CGFloat { tops[range.upperBound] - tops[range.lowerBound] }
        var height: CGFloat { tops[tops.count - 1] }
    }

    /// What is known of a line's height whatever the width.
    private enum Shape {
        case fixed(CGFloat)
        /// Text in the font alone, and how wide it is on one line.
        case plain(CGFloat)
        /// Text that needs other fonts, or a note: SwiftUI has to be asked.
        case other(width: CGFloat, height: CGFloat)
    }

    private struct File {
        var diff: GitDiff
        var shapes: [Shape]
        var numberWidth: CGFloat
        var width: CGFloat
        var lines: Lines
    }

    private var files: [String: File] = [:]
    private var font = NSFont.systemFont(ofSize: 0)
    private var isMonospaced = false
    private var digitWidth: CGFloat = 0
    /// A row of one line of code, one that lacks a number, which can be a
    /// little taller, and what each further line adds.
    private var rowHeight: CGFloat = 0
    private var unnumberedRowHeight: CGFloat = 0
    private var lineHeight: CGFloat = 0
    private var hunkHeight: CGFloat = 0
    /// A line's height as TextKit has it, which is not always SwiftUI's. Both break lines alike.
    private var textKitHeight: CGFloat = 1
    private let host = NSHostingController(rootView: AnyView(EmptyView()))

    /// The lines of a file, whose rows are `width` wide.
    func lines(of diff: GitDiff, key: String, width: CGFloat, font: NSFont) -> Lines {
        if font != self.font { use(font) }
        var file = files[key]
        if file?.diff != diff {
            let largest = diff.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
            file = File(
                diff: diff, shapes: diff.lines.map(shape), numberWidth: CGFloat(max(2, String(largest).count)) * digitWidth + 4,
                width: -1, lines: Lines(tops: [0], numberWidth: 0))
        }
        guard var file else { return Lines(tops: [0], numberWidth: 0) }
        if file.width != width {
            var tops: [CGFloat] = [0]
            tops.reserveCapacity(diff.lines.count + 1)
            for (line, shape) in zip(diff.lines, file.shapes) {
                tops.append(tops[tops.count - 1] + height(of: line, shape, numberWidth: file.numberWidth, width: width))
            }
            file.width = width
            file.lines = Lines(tops: tops, numberWidth: file.numberWidth)
            files[key] = file
        }
        return file.lines
    }

    private func use(_ font: NSFont) {
        self.font = font
        isMonospaced = Appearance.isMonospaced(font)
        files = [:]
        digitWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        func row(_ kind: GitDiff.Line.Kind, _ text: String) -> CGFloat {
            rowHeight(GitDiff.Line(id: 0, kind: kind, text: text, old: kind == .added ? nil : 1, new: 1), numberWidth: 40, width: Self.wide)
        }
        rowHeight = row(.context, "x")
        lineHeight = row(.context, "x\nx") - rowHeight
        unnumberedRowHeight = row(.added, "x")
        hunkHeight = row(.hunk, "x")
        textKitHeight = size("x", width: Self.wide).height
    }

    private static let wide: CGFloat = 1_000_000
    /// As far as TextKit's and SwiftUI's own tab stops go, 28 points each.
    private static let tab: CGFloat = 28
    private static let lastTab: CGFloat = 336

    private func shape(of line: GitDiff.Line) -> Shape {
        let isPlain = line.text.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F || $0 == 0x09 } || isInFont(line.text)
        switch line.kind {
        case .hunk: return .fixed(isPlain ? hunkHeight : rowHeight(line, numberWidth: 0, width: Self.wide))
        case .note: break
        case .context, .added, .deleted:
            guard isPlain, isMonospaced else { break }
            let tabs = line.text.utf8.count { $0 == 0x09 }
            let most = CGFloat(line.text.utf16.count - tabs) * digitWidth + CGFloat(tabs) * Self.tab
            if tabs == 0 || most < Self.lastTab { return .plain(most) }
            // A tab past the last stop breaks the line, however wide it is.
            let whole = size(line.text, width: Self.wide)
            return .plain(whole.height < textKitHeight * 1.5 ? whole.width : .infinity)
        }
        let text = Text(line.text).italic(line.kind == .note).font(Font(font as CTFont)).fixedSize()
        host.rootView = AnyView(text)
        let width = line.text.contains("\t") ? .infinity : host.sizeThatFits(in: CGSize(width: Self.wide, height: Self.wide)).width
        return .other(width: width, height: rowHeight(line, numberWidth: 40, width: Self.wide))
    }

    private func height(of line: GitDiff.Line, _ shape: Shape, numberWidth: CGFloat, width: CGFloat) -> CGFloat {
        // What is left for the text beside its padding, numbers and sign.
        let room = width - (line.kind == .note ? DiffLineRow.notePadding * 2 : DiffLineRow.besideCode + numberWidth * 2)
        let one = line.old == nil || line.new == nil ? unnumberedRowHeight : rowHeight
        switch shape {
        case .fixed(let height): return height
        // A point to spare, as the widths are sums of fractions.
        case .plain(let width) where width < room - 1: return one
        case .other(let width, let height) where width < room - 1: return height
        case .plain:
            let count = (size(line.text, width: max(room, 1)).height / textKitHeight).rounded()
            return one + (max(count, 1) - 1) * lineHeight
        case .other: return rowHeight(line, numberWidth: numberWidth, width: width)
        }
    }

    /// Whether the font has every character, each as wide as a digit.
    private func isInFont(_ text: String) -> Bool {
        let units = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        guard units.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }), CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) else { return false }
        var advances = [CGSize](repeating: .zero, count: units.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, units.count)
        return advances.allSatisfy { abs($0.width - digitWidth) < 0.01 }
    }

    private func size(_ text: String, width: CGFloat) -> CGSize {
        (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).size
    }

    private func rowHeight(_ line: GitDiff.Line, numberWidth: CGFloat, width: CGFloat) -> CGFloat {
        let row = DiffLineRow(line: line, tokens: nil, colors: CodeColors(Appearance()), numberWidth: numberWidth, wraps: true)
        host.rootView = AnyView(row.font(Font(font as CTFont)))
        return host.sizeThatFits(in: CGSize(width: width, height: Self.wide)).height
    }
}
