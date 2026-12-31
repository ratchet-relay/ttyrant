import AppKit
import SwiftUI
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct DiffHeightsTests {
    /// Worked out or drawn, a line is as tall.
    @Test(arguments: ["Menlo", "Monaco", "Courier New", "Helvetica", nil]) func aLineIsAsTallAsItsRow(family: String?) async throws {
        // Nil is a monospaced font that does not say so.
        let font = try family.map { try #require(NSFont(name: $0, size: 12)) } ?? unflaggedMonospacedFont()
        let words = [
            "let", "value(of:", "a_much_longer_identifier", "/usr/local/share/x.swift", "->", "\"text\"", "x-y-z", "\t", "  ", "https://example.com/a?b=c&d=e",
            "caf\u{E9}", "\u{2192}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "e\u{301}",
        ]
        var lines: [GitDiff.Line] = [
            .init(id: 0, kind: .hunk, text: "@@ -1,2 +1,2 @@ " + String(repeating: "long ", count: 80)),
            .init(id: 1, kind: .note, text: String(repeating: "A note that wraps. ", count: 20)), .init(id: 2, kind: .note, text: "Short."),
            .init(id: 3, kind: .context, text: "", old: 1, new: 1),
        ]
        for id in 4..<150 {
            // Most only of words any font has.
            let pool = id % 3 == 0 ? words.count : id % 3 == 1 ? 10 : 7
            let text = (0..<(id * 7 % 40)).map { words[($0 * $0 + $0 * id + id) % pool] }.joined(separator: id % 2 == 0 ? " " : "")
            lines.append(.init(id: id, kind: id % 5 == 0 ? .added : .context, text: text, old: id % 5 == 0 ? nil : id, new: 1000 + id))
        }
        var diff = GitDiff()
        diff.lines = lines
        let heights = DiffHeights()
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        let review = DiffRowView()
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        for width in [380.0, 517, 760, 1060] {
            let measured = heights.lines(of: diff, key: "a", width: width, font: font)
            for (index, line) in lines.enumerated() {
                // The other tests need the main thread too.
                if index % 10 == 0 { await Task.yield() }
                let row = DiffLineRow(line: line, tokens: nil, colors: CodeColors(Appearance()), numberWidth: measured.numberWidth, wraps: true)
                host.rootView = AnyView(row.font(Font(font as CTFont)))
                let drawn = host.sizeThatFits(in: CGSize(width: width, height: 100_000)).height
                #expect(measured.height(index..<index + 1) == drawn, "\(width) \(line.text.debugDescription)")
                // A review draws it in as much, and breaks it into as many lines: neither squeezed nor spread.
                review.frame = NSRect(x: 0, y: 0, width: width, height: drawn)
                review.show(
                    .init(
                        line: line, tokens: [], numberWidth: measured.numberWidth, font: font, colors: DiffLineColors(code: CodeColors(Appearance())),
                        found: nil, isCurrent: false))
                if let pitch = review.pitch {
                    #expect(abs(pitch - lineHeight) < lineHeight * 0.35, "\(width) \(pitch) \(review.lineCount) \(line.text.debugDescription)")
                }
            }
        }
    }
}
