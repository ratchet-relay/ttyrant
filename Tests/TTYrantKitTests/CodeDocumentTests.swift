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

    // MARK: Code or text

    @Test func aPlaceIsTextInAStringOrACommentAndCodeAnywhereElse() {
        let document = CodeDocument("a \"b\" c /* d\ne */ f", syntax: .byLine(ToySyntax()))
        finish(document)
        #expect([0, 1, 5, 6, 7, 12, 17, 18].map(document.place(at:)) == [.code, .code, .code, .code, .code, .code, .code, .code])
        #expect([2, 3, 4, 8, 11, 13, 15, 16].map(document.place(at:)) == [.text, .text, .text, .text, .text, .text, .text, .text])
    }

    /// The end of a token cannot say what is typed after it.
    @Test func whatWouldBeTypedIsReadWithoutWritingIt() {
        let document = CodeDocument("x \"open\ny \"closed\"\n/* a\nb */ c", syntax: .byLine(ToySyntax()))
        finish(document)
        let version = document.version
        #expect(document.place(of: "(", at: 7) == .text)
        #expect(document.place(of: "(", at: 18) == .code)
        #expect(document.place(of: "(", at: 0) == .code)
        // In a comment that a line above opened, and after its end.
        #expect(document.place(of: "(", at: 24) == .text)
        #expect(document.place(of: "(", at: 29) == .code)
        #expect(document.version == version && document.text == "x \"open\ny \"closed\"\n/* a\nb */ c" && document.isUpToDate)
    }

    @Test func whereTheTextIsNotReadYetAPlaceIsNotKnown() {
        let document = CodeDocument("a\n/* b\nc */ d", syntax: .byLine(ToySyntax()))
        #expect(document.place(at: 0) == .unknown && document.isInText(at: 0, apartFrom: 0) == nil)
        // The first line has nothing before it to wait for.
        #expect(document.place(of: "(", at: 0) == .code && document.place(of: "(", at: 8) == .unknown)
        finish(document)
        #expect(document.place(at: 8) == .text && document.place(of: "(", at: 8) == .text)
        document.edit(NSRange(location: 2, length: 0), with: "x")
        #expect(document.place(at: 0) == .code)
        #expect(document.place(at: 3) == .unknown && document.place(at: 9) == .unknown)
        #expect(document.isInText(at: 9, apartFrom: 3) == nil)
        // Its own line may be stale, but not what it starts with.
        #expect(document.place(of: "(", at: 3) == .code && document.place(of: "(", at: 9) == .unknown)
        finish(document)
        #expect(document.place(at: 9) == .text && document.place(of: "(", at: 9) == .text)
    }

    /// Bash's tokens lie over each other: a variable in a string is code.
    @Test func withTokensOverEachOtherTheTopmostSays() {
        let text = "echo \"a $(ls /x) b ${y} (c)\" # d ("
        let document = CodeDocument(text, syntax: .byText(BashSyntax()))
        finish(document)
        func place(_ part: String) -> CodePlace { document.place(at: (text as NSString).range(of: part).location) }
        #expect(place("a $") == .text && place("$(") == .code && place("ls") == .code && place("/x") == .code && place(") b") == .code)
        #expect(place(" b ") == .text && place("{y") == .code && place("(c") == .text && place("# d") == .text)
        let open = CodeDocument("echo \"a $\" b", syntax: .byText(BashSyntax()))
        finish(open)
        #expect(open.place(of: "(", at: 9) == .code && open.place(of: "{", at: 9) == .code)
        #expect(open.place(of: "(", at: 8) == .text && open.place(of: "(", at: 12) == .code)
        // With no syntax everything is code.
        #expect(CodeDocument("'a'").place(of: "(", at: 1) == .code)
    }

    /// A bracket in a string does not close one outside of it.
    @Test func aStringHoldsABracketApartFromOneOutsideOfIt() {
        let document = CodeDocument("f(\":)\n\"a (b)\" (c)\n/* (\n) */", syntax: .byLine(ToySyntax()))
        finish(document)
        #expect(document.isInText(at: 4, apartFrom: 1) == true)
        // Both in one string, and both outside of any.
        #expect(document.isInText(at: 11, apartFrom: 9) == false)
        #expect(document.isInText(at: 16, apartFrom: 14) == false)
        // A comment over two lines holds them together only in one line.
        #expect(document.isInText(at: 23, apartFrom: 21) == true)
    }

    /// A quote that ends a string, and not one that starts it.
    @Test func theEndOfAStringIsToldFromItsStart() {
        let document = CodeDocument("x \"a\" \"\" y\n\"b", syntax: .byLine(ToySyntax()))
        #expect(document.endsText(at: 4) == nil)
        finish(document)
        #expect([2, 3, 4, 5, 6, 7, 8, 11, 12].map(document.endsText(at:)) == [false, false, true, false, false, true, false, false, true])
        // Bash leaves a `$(…)` out of its string: the quote after it ends what is left.
        let text = "echo \"a $\" \"$(ls) \" \"$(ls)\""
        let bash = CodeDocument(text, syntax: .byText(BashSyntax()))
        finish(bash)
        #expect([9, 18, 26].map(bash.endsText(at:)) == [true, true, false])
    }

    // MARK: For indentation

    @Test func theLastCodeOfALineIsBeforeItsSpacesAndComments() {
        let text = "a {  \nb ( /* c */ \n/* d\ne */\n\"f {\"\n\n  "
        let document = CodeDocument(text, syntax: .byLine(ToySyntax()))
        finish(document)
        let ns = text as NSString
        func end(ofLine line: Int) -> Int { NSMaxRange(document.range(of: line)) }
        #expect(document.lastCode(before: end(ofLine: 0)) == .at(2))
        // Up to the place, and no further.
        #expect(document.lastCode(before: 2) == .at(0) && document.lastCode(before: 0) == .nothing)
        #expect(document.lastCode(before: end(ofLine: 1)) == .at(ns.range(of: "(").location))
        // A comment that goes on, and the line it ends in.
        #expect(document.lastCode(before: end(ofLine: 2)) == .nothing && document.lastCode(before: end(ofLine: 3)) == .nothing)
        // A string is not passed over: what it ends in is asked of it.
        #expect(document.lastCode(before: end(ofLine: 4)) == .at(end(ofLine: 4) - 1))
        #expect(document.place(at: end(ofLine: 4) - 2) == .text)
        #expect(document.lastCode(before: end(ofLine: 5)) == .nothing && document.lastCode(before: end(ofLine: 6)) == .nothing)
        // A line that is still to be read.
        document.edit(NSRange(location: 0, length: 0), with: "x")
        #expect(document.lastCode(before: 3) == .unknown && document.isKeyword(at: 0) == nil)
    }

    @Test func aKeywordIsOneByTheTopmostToken() {
        let text = "if x; then echo \"fi\"; fi # fi"
        let document = CodeDocument(text, syntax: .byText(BashSyntax()))
        #expect(document.isKeyword(at: 0) == nil)
        finish(document)
        let ns = text as NSString
        #expect(document.isKeyword(at: 0) == true && document.isKeyword(at: ns.range(of: "then").location) == true)
        #expect(document.isKeyword(at: ns.range(of: "echo").location) == false && document.isKeyword(at: 3) == false)
        #expect(document.isKeyword(at: ns.range(of: "\"fi").location + 1) == false)
        #expect(document.isKeyword(at: ns.range(of: "; fi").location + 2) == true)
        #expect(document.isKeyword(at: ns.length - 1) == false)
    }

    @Test func theCodeAboveComesFromTheLastBackWithoutComments() {
        let text = "if x; then # fi\n  echo \"a b\"\nfi"
        let document = CodeDocument(text, syntax: .byText(BashSyntax()))
        var parts: [CodePart] = []
        func read(_ location: Int) {
            parts = []
            document.codeAbove(location, longest: 4) { part in
                parts.append(part)
                return true
            }
        }
        let last = (text as NSString).length
        read(last)
        #expect(parts.isEmpty)
        finish(document)
        read(last)
        #expect(parts.map { $0.isText ? "text" : $0.word ?? $0.unit.map(String.init) ?? "" } == ["text", "echo", "then", ";", "x", "if"])
        #expect(parts.map(\.isKeyword) == [false, false, true, false, false, true])
        #expect(parts.first?.range == (text as NSString).range(of: "\"a b\""))
        read(0)
        #expect(parts.isEmpty)
    }

    /// Each question went through every line below what was read last: a
    /// bracket over one with many in between took most of a second.
    @Test func askingManyTimesDoesNotGoThroughTheLinesEachTime() {
        let document = CodeDocument(String(repeating: "(a)\n", count: 100_000), syntax: .byLine(ToySyntax()))
        finish(document)
        document.edit(NSRange(location: 1, length: 0), with: "b")
        finish(document)
        let elapsed = ContinuousClock().measure {
            for at in 0..<5000 { #expect(document.isInText(at: at, apartFrom: 0) == false) }
        }
        print("asking 5000 times took \(elapsed)")
        #expect(elapsed < .seconds(2))
    }

    /// Each word looked for its token from the end of the line: a line of a
    /// megabyte took seconds, on a key.
    @Test func theCodeOfOneLongLineIsReadInOnePass() {
        struct Words: TextSyntax {
            func read(_ text: String) -> [CodeToken] {
                (0..<text.utf16.count / 4).map { CodeToken(kind: .keyword, range: NSRange(location: $0 * 4, length: 3)) }
            }
        }
        let document = CodeDocument(String(repeating: "end ", count: 100_000) + "\n", syntax: .byText(Words()))
        finish(document)
        var count = 0
        let elapsed = ContinuousClock().measure {
            document.codeAbove(400_001, longest: 3) { part in
                count += part.isKeyword ? 1 : 0
                return true
            }
        }
        print("one long line took \(elapsed)")
        #expect(count == 100_000 && elapsed < .seconds(2))
    }
}
