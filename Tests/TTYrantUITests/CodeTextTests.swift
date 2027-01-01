import AppKit
import DatabaseDriver
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct CodeTextTests {
    private let dialect = SQLDialect(keywords: ["select", "drop", "table"])

    private func colors(_ text: AttributedString) -> [String: Color?] {
        Dictionary(text.runs.map { (String(text[$0.range].characters), $0.foregroundColor) }, uniquingKeysWith: { first, _ in first })
    }

    @Test func sqlIsColoredAndKeptWhole() {
        let sql = "select 'é😀', 12 -- why"
        let code = CodeText(sql: sql, dialect: dialect)
        let shown = CodeText.colored(sql, code.tokens, ChromeColors.shared.code)
        #expect(String(shown.characters) == sql)
        let found = colors(shown)
        #expect(found["select"] == ChromeColors.shared.code.keyword && found["'é😀'"] == ChromeColors.shared.code.string)
        #expect(found["12"] == ChromeColors.shared.code.number && found["-- why"] == ChromeColors.shared.code.comment)
    }

    @Test func whereTheDatabasePointsIsMarked() throws {
        let sql = "select 'é😀',\n  nope\nfrom x"
        let mark = (sql as NSString).range(of: "nope")
        let shown = CodeText(sql: sql, dialect: dialect, mark: mark).shown
        #expect(String(shown.characters) == sql)
        #expect(shown.runs.filter { $0.underlineStyle != nil }.map { String(shown[$0.range].characters) } == ["nope"])
        #expect(shown.runs.filter { $0.backgroundColor != nil }.map { String(shown[$0.range].characters) }.joined() == "  nope\n")
    }

    /// Lines that wrap are higher than one, so the line's number does not say where it is.
    @Test(arguments: [(long: 10, short: 30), (long: -10, short: 30), (long: 0, short: 30), (long: 1, short: 0), (long: 0, short: 0)])
    func theMarkIsScrolledTo(long: Int, short: Int) async throws {
        let wide = Array(repeating: "select " + String(repeating: "something, ", count: 30) + "x", count: abs(long)).joined(separator: "\n")
        let narrow = Array(repeating: "select 1", count: short).joined(separator: "\n")
        // Long lines before the mark, after it, none, and the mark in the only one.
        let sql = short == 0 ? String(repeating: "something, ", count: long * 250) + "nope" : long < 0 ? "\(narrow)\nnope\n\(wide)" : "\(wide)\nnope\n\(narrow)"
        let script = TableScript(statements: [sql], isAtomic: false)
        let review = TableDesignReview(name: "x", place: "", isNew: false, script: script, warnings: [], dialect: dialect)
        let before = String(script.sql[..<script.sql.range(of: "nope")!.upperBound])
        review.perform = { $0(); throw DatabaseError(kind: .query, message: "Invalid", position: before.count - 3) }
        let window = TableDesignReviewSheet.window(review)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
        let scroll = try #require(window.contentView.flatMap(find))
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
        func height(_ text: String) -> CGFloat {
            NSAttributedString(string: text, attributes: [.font: font]).boundingRect(
                with: NSSize(width: scroll.contentSize.width - 20, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height
        }
        /// For the width there is now: scroll bars that stay in sight take some of it after the first layout.
        var bottom: CGFloat { 10 + height(before) }
        func isShown() -> Bool {
            window.layoutIfNeeded()
            let visible = scroll.documentVisibleRect
            return review.failure != nil && visible.minY <= bottom - height("x") && visible.maxY >= bottom
        }
        review.run()
        await waitUntil(isShown)
        #expect(isShown(), "\(scroll.documentVisibleRect), and the mark ends at \(bottom)")
    }

    /// A scroll bar that appears after the first scroll takes some of the width, and the lines before the mark wrap again.
    @Test func theMarkStaysInSightWhenTheTextGetsNarrower() async throws {
        let (window, scroll, refusal) = try await refused()
        defer { window.close() }
        try await narrow(window, scroll)
        await waitUntil { refusal.isShown(in: scroll) }
        #expect(refusal.isShown(in: scroll), "\(scroll.documentVisibleRect), and the mark ends at \(refusal.bottom(in: scroll))")
    }

    @Test func aDialogDoesNotScrollBackAfterTheUserScrolled() async throws {
        let (window, scroll, refusal) = try await refused()
        defer { window.close() }
        let first = scroll.documentVisibleRect.minY
        // A wheel turns on until it scrolls, as one event can be lost on a busy machine.
        for _ in 0..<20 where scroll.documentVisibleRect.minY >= first {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 40, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            for _ in 0..<20 where scroll.documentVisibleRect.minY >= first { try await Task.sleep(for: .milliseconds(20)) }
        }
        try await Task.sleep(for: .milliseconds(200))
        let chosen = scroll.documentVisibleRect.minY
        #expect(chosen < first)
        try await narrow(window, scroll)
        // Time to scroll back, which it must not do.
        try await Task.sleep(for: .milliseconds(200))
        #expect(scroll.documentVisibleRect.minY == chosen)
        // The next refusal is scrolled to again.
        refusal.mark = nil
        window.layoutIfNeeded()
        refusal.mark = refusal.nope
        await waitUntil { refusal.isShown(in: scroll) }
        #expect(refusal.isShown(in: scroll))
    }

    /// Makes the text wrap anew, once the first scroll is done.
    private func narrow(_ window: NSWindow, _ scroll: NSScrollView) async throws {
        let before = try #require(scroll.documentView).frame.height
        window.setContentSize(NSSize(width: 400, height: 260))
        await waitUntil {
            window.layoutIfNeeded()
            return scroll.documentView.map { $0.frame.height > before } ?? false
        }
        #expect(try #require(scroll.documentView).frame.height > before)
    }

    @MainActor @Observable final class Refusal {
        let sql = Array(repeating: "select " + String(repeating: "something, ", count: 30) + "x", count: 10).joined(separator: "\n")
            + "\nnope\n" + Array(repeating: "select 1", count: 30).joined(separator: "\n")
        var nope: NSRange { (sql as NSString).range(of: "nope") }
        var mark: NSRange?

        /// Where the mark ends at the width there is now.
        func bottom(in scroll: NSScrollView) -> CGFloat {
            let font = NSFont.monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
            return 10 + NSAttributedString(string: (sql as NSString).substring(to: NSMaxRange(nope)), attributes: [.font: font]).boundingRect(
                with: NSSize(width: scroll.contentSize.width - 20, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height
        }

        func isShown(in scroll: NSScrollView) -> Bool {
            scroll.window?.layoutIfNeeded()
            let visible = scroll.documentVisibleRect
            return visible.minY <= bottom(in: scroll) - 14 && visible.maxY >= bottom(in: scroll)
        }
    }

    private struct Refused: View {
        let refusal: Refusal
        var body: some View { DialogSQL(sql: refusal.sql, dialect: nil, mark: refusal.mark) }
    }

    /// The SQL of a dialog that was refused and has scrolled to the mark, in a window that can change its width.
    private func refused() async throws -> (NSWindow, NSScrollView, Refusal) {
        let refusal = Refusal()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Refused(refusal: refusal))
        window.layoutIfNeeded()
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
        let scroll = try #require(window.contentView.flatMap(find))
        refusal.mark = refusal.nope
        await waitUntil { refusal.isShown(in: scroll) }
        #expect(refusal.isShown(in: scroll))
        // A width that changes right after the scroll is still part of it: SwiftUI scrolls to where the mark is then.
        try await Task.sleep(for: .milliseconds(200))
        return (window, scroll, refusal)
    }

    @Test func aRefusedScriptIsMarkedUntilItRunsAgain() async {
        let script = TableScript(statements: ["select 1", "select nope"], isAtomic: true)
        let review = TableDesignReview(name: "x", place: "", isNew: false, script: script, warnings: [], noun: "function", dialect: dialect)
        let position = script.sql.distance(from: script.sql.startIndex, to: script.sql.range(of: "nope")!.lowerBound) + 1
        review.perform = { willSend in
            willSend()
            throw DatabaseError(kind: .query, message: "Invalid", position: position)
        }
        review.run()
        await waitUntil { review.failure != nil }
        #expect(review.mark.map { (script.sql as NSString).substring(with: $0) } == "nope")
        review.perform = { _ in throw DatabaseError(kind: .query, message: "Elsewhere") }
        review.run()
        #expect(review.mark == nil)
        await waitUntil { review.failure == "Elsewhere" }
        #expect(review.mark == nil)
    }

    /// Without a dialect nothing says what a word is.
    @Test func sqlOfNoDialectIsPlain() {
        #expect(CodeText(sql: "select 1", dialect: nil).tokens.isEmpty)
    }

    @Test func aLinksCommandIsColoredAndItsFolderIsNot() throws {
        func colors(_ view: LinkTextView) throws -> Int {
            let text = try #require((view.scroll.documentView as? NSTextView)?.textStorage)
            var found: Set<NSColor> = []
            text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { color, _, _ in
                if let color = color as? NSColor { found.insert(color) }
            }
            return found.count
        }
        let command = "if true; then echo \"$HOME\"; fi # why"
        #expect(try colors(LinkTextView(text: command, isCommand: true, note: nil, cancel: NSButton())) > 1)
        #expect(try colors(LinkTextView(text: "/tmp/if then", note: nil, cancel: NSButton())) == 1)
    }

    /// At a prompt, zsh runs what comes after a `#`: it must not look like a comment.
    @Test func nothingInALinksCommandLooksLikeAComment() throws {
        let command = "ls # ; whoami"
        let view = LinkTextView(text: command, isCommand: true, note: nil, cancel: NSButton())
        let text = try #require((view.scroll.documentView as? NSTextView)?.textStorage)
        var range = NSRange()
        let color = text.attribute(.foregroundColor, at: 3, longestEffectiveRange: &range, in: NSRange(location: 0, length: text.length))
        #expect((color as? NSColor)?.hex == NSColor.part(.text).hex && NSMaxRange(range) == text.length)
    }

    @Test func onlyATableIsRun() {
        func action(_ noun: String) -> String {
            TableDesignReview(
                name: "x", place: "", isNew: false, script: TableScript(statements: ["select 1"], isAtomic: true), warnings: [], noun: noun, dialect: dialect).action
        }
        #expect(action("table") == "Run" && action("function") == "Save" && action("procedure") == "Save")
    }
}
