import Foundation
import Testing
@testable import TTYrantKit

/// Words, `"strings"` in a line and `/* comments */` over several.
private struct ToySyntax: LineSyntax {
    final class Reads { var lines = 0 }
    var reads = Reads()

    func read(_ line: String, after state: Bool?) -> (tokens: [CodeToken], end: Bool) {
        reads.lines += 1
        let units = Array(line.utf16)
        var (tokens, at, isComment) = ([CodeToken](), 0, state ?? false)
        func isPair(_ a: Character, _ b: Character) -> Bool {
            at + 1 < units.count && units[at] == a.utf16.first && units[at + 1] == b.utf16.first
        }
        while at < units.count {
            let start = at
            if isComment || isPair("/", "*") {
                if !isComment { at += 2 }
                isComment = true
                while at < units.count, !isPair("*", "/") { at += 1 }
                if at < units.count { (at, isComment) = (at + 2, false) }
                tokens.append(CodeToken(kind: .comment, range: NSRange(location: start, length: at - start)))
            } else if units[at] == 34 {
                at += 1
                while at < units.count, units[at] != 34 { at += 1 }
                at = min(at + 1, units.count)
                tokens.append(CodeToken(kind: .string, range: NSRange(location: start, length: at - start)))
            } else {
                at += 1
            }
        }
        return (tokens, isComment)
    }
}

private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

@Suite struct CodeDocumentTests {
    private func lines(_ document: CodeDocument) -> [String] { (0..<document.count).map(document.text(of:)) }
    private func finish(_ document: CodeDocument) { while !document.isUpToDate { _ = document.update(within: .seconds(1)) } }

    @Test func linesEndAtEveryKindOfBreak() {
        #expect(lines(CodeDocument("")) == [""])
        #expect(lines(CodeDocument("a\n")) == ["a", ""])
        #expect(lines(CodeDocument("a\r\nb\rc\n\r\nd\u{2028}e\u{2029}f\u{85}g")) == ["a", "b", "c", "", "d", "e", "f", "g"])
    }

    /// A `\r\n` is one break, also when the halves come or go one by one.
    @Test func halvesOfABreakJoinAndPart() {
        let document = CodeDocument("a\rx\nb")
        #expect(lines(document) == ["a", "x", "b"])
        document.edit(NSRange(location: 2, length: 1), with: "")
        #expect(lines(document) == ["a", "b"])
        document.edit(NSRange(location: 2, length: 0), with: "y")
        #expect(lines(document) == ["a", "y", "b"])
        document.edit(NSRange(location: 3, length: 1), with: "")
        #expect(lines(document) == ["a", "yb"])
        document.edit(NSRange(location: 2, length: 0), with: "\n")
        #expect(lines(document) == ["a", "yb"] && document.text == "a\r\nyb")
    }

    @Test func everyEditRaisesTheVersion() {
        let document = CodeDocument("a")
        document.edit(NSRange(location: 1, length: 0), with: "b")
        document.edit(NSRange(location: 1, length: 1), with: "")
        #expect(document.version == 2 && document.text == "a")
    }

    @Test func readingStopsWhereTheStateIsWhatItWas() {
        let toy = ToySyntax()
        let document = CodeDocument(Array(repeating: "\"a\" b", count: 100).joined(separator: "\n"), syntax: .byLine(toy))
        #expect(document.update(within: .seconds(10)) == IndexSet(integersIn: 0..<100) && toy.reads.lines == 100)
        #expect(document.update(within: .seconds(10)).isEmpty && toy.reads.lines == 100)
        // An edited line is given out even if its tokens are the same: the
        // editor's colors for what was typed are not there yet.
        document.edit(NSRange(location: document.range(of: 50).location + 4, length: 1), with: "c")
        #expect(document.update(within: .seconds(10)) == [50] && toy.reads.lines == 101)
        // A comment left open changes every line below it, and closing it changes them back.
        document.edit(NSRange(location: document.range(of: 50).location, length: 0), with: "/*")
        #expect(document.update(within: .seconds(10)) == IndexSet(integersIn: 50..<100))
        document.edit(NSRange(location: document.range(of: 60).location, length: 0), with: "*/")
        #expect(document.update(within: .seconds(10)) == IndexSet(integersIn: 60..<100))
    }

    @Test func readingStopsWhenItsTimeIsOver() {
        let document = CodeDocument(Array(repeating: "\"a\"", count: 20).joined(separator: "\n"), syntax: .byLine(ToySyntax()))
        for line in 0..<20 {
            #expect(!document.isUpToDate && document.update(within: .zero) == [line])
        }
        #expect(document.isUpToDate)
    }

    @Test func onlyLinesWithOtherTokensAreGivenOutForAWholeText() {
        let document = CodeDocument("echo one\necho 'two'\necho three", syntax: .byText(BashSyntax()))
        #expect(document.update(within: .zero) == [0, 1, 2] && document.isUpToDate)
        document.edit(NSRange(location: 5, length: 0), with: "x")
        #expect(document.update(within: .zero) == [0])
        // The quote that opens here closes where the other opened.
        document.edit(NSRange(location: 5, length: 0), with: "'")
        #expect(document.update(within: .zero) == [0, 1, 2])
    }

    @Test func aTokenOverSeveralLinesIsInEachOfThem() {
        let document = CodeDocument("echo 'a\r\n\r\nb' c", syntax: .byText(BashSyntax()))
        _ = document.update(within: .zero)
        let strings = (0..<3).map { document.tokens(of: $0).filter { $0.kind == .string }.map(\.range) }
        #expect(strings == [[NSRange(location: 5, length: 2)], [], [NSRange(location: 0, length: 2)]])
    }

    @Test func anotherSyntaxReadsItAllAgain() {
        let document = CodeDocument("\"a\"\nb", syntax: .byLine(ToySyntax()))
        _ = document.update(within: .seconds(10))
        document.syntax = nil
        #expect(document.update(within: .zero) == [0] && document.tokens(of: 0).isEmpty)
    }

    /// What was read bit by bit is what reading the text afresh gives.
    @Test(arguments: 0..<8) func editsLeaveWhatReadingAfreshGives(seed: UInt64) {
        var numbers = SeededNumbers(state: seed &* 7919 &+ 13)
        let pieces = ["/*", "*/", "\"", "'", "\n", "\r", "\r\n", "x", "", "é😀", "\n\n", "\u{2028}", "$(", ")", "# a", "<<E\n", "E\n", "a \"b\"\nc"]
        for round in 0..<60 {
            let syntax: CodeSyntax = round % 2 == 0 ? .byLine(ToySyntax()) : .byText(BashSyntax())
            var text = (0..<30).map { _ in pieces.randomElement(using: &numbers)! }.joined() as NSString
            let document = CodeDocument(text as String, syntax: syntax)
            for _ in 0..<15 {
                let start = Int.random(in: 0...text.length, using: &numbers)
                var range = NSRange(location: start, length: Int.random(in: 0...min(12, text.length - start), using: &numbers))
                // Half a character is no edit that an editor makes.
                if text.length > 0 { range = text.rangeOfComposedCharacterSequences(for: range) }
                if Bool.random(using: &numbers) { range.length = 0 }
                let new = pieces.randomElement(using: &numbers)!
                text = text.replacingCharacters(in: range, with: new) as NSString
                document.edit(range, with: new)
                for _ in 0..<Int.random(in: 0...3, using: &numbers) { _ = document.update(within: .zero) }
            }
            finish(document)
            let fresh = CodeDocument(text as String, syntax: syntax)
            finish(fresh)
            #expect(document.text == text as String)
            #expect((0..<document.count).map(document.range(of:)) == (0..<fresh.count).map(fresh.range(of:)))
            #expect((0..<document.count).map(document.tokens(of:)) == (0..<fresh.count).map(fresh.tokens(of:)))
            // And lines are where AppKit has them.
            var (starts, at) = ([0], 0)
            while at < text.length {
                var (end, contents) = (0, 0)
                text.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: at, length: 0))
                if end > contents { starts.append(end) }
                at = end
            }
            #expect((0..<document.count).map { document.range(of: $0).location } == starts)
        }
    }
}
