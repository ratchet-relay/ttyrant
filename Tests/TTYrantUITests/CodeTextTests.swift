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
        #expect(DialogSQL.depth(of: mark, in: sql) == 0.5 && DialogSQL.depth(of: mark, in: "one line, nope") == 0)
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
