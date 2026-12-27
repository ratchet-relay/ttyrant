import Foundation
import Testing
@testable import TTYrantKit

/// How one indent is written and counted, with tabs and with spaces.
@Suite struct CodeIndentTests {
    @Test func theStandardIsTabsAndFourWide() {
        #expect(CodeIndent.standard == CodeIndent(usesSpaces: false, width: 4))
        #expect(CodeIndent.widths == 1...16)
    }

    @Test func oneIndentIsATabOrTheWidthInSpaces() {
        #expect(CodeIndent(width: 2).text == "\t")
        #expect(CodeIndent(usesSpaces: true, width: 2).text == "  ")
        #expect(CodeIndent(usesSpaces: true, width: 8).text == "        ")
    }

    @Test func tabWritesSpacesUpToWhereATabWouldEnd() {
        let spaces = CodeIndent(usesSpaces: true, width: 4)
        #expect((0...8).map { spaces.tab(atColumn: $0).count } == [4, 3, 2, 1, 4, 3, 2, 1, 4])
        #expect(CodeIndent(usesSpaces: true, width: 1).tab(atColumn: 7) == " ")
        #expect(CodeIndent(width: 4).tab(atColumn: 3) == "\t")
    }

    @Test func aColumnCountsEachTabToItsStop() {
        let indent = CodeIndent(width: 4)
        let text = "ab\n\tx\ta \tb" as NSString
        // The second line: a tab, `x`, a tab, `a`, a space, a tab, `b`.
        #expect((3...10).map { indent.column(of: $0, in: text) } == [0, 4, 5, 8, 9, 10, 12, 13])
        #expect(CodeIndent(width: 2).column(of: 6, in: text) == 4)
        #expect(indent.column(of: 2, in: text) == 2 && indent.column(of: 0, in: text) == 0)
    }

    @Test(arguments: [
        ("\t\tx", 4, 1), ("      x", 4, 4), (" \tx", 4, 2), ("   \tx", 4, 4), ("\t  x", 4, 1), ("  x", 4, 2), ("x", 4, 0), ("", 4, 0),
        // Four spaces are no tab's own any more: they are one indent, and the tab the next.
        ("    \tx", 4, 4),
        ("      x", 2, 2), (" \tx", 2, 2), ("  \tx", 2, 2), ("   x", 8, 3), ("         x", 8, 8), ("  x", 1, 1), ("\tx", 1, 1),
    ])
    func theFirstIndentOfALineGoesByWhatTheLineHas(line: String, width: Int, length: Int) {
        let text = line as NSString
        for usesSpaces in [false, true] {
            let indent = CodeIndent(usesSpaces: usesSpaces, width: width)
            #expect(indent.firstIndent(of: NSRange(location: 0, length: text.length), in: text) == length)
        }
    }

    @Test func theFirstIndentIsCountedFromTheLinesStart() {
        let text = "a\n  \tb" as NSString
        #expect(CodeIndent.standard.firstIndent(of: NSRange(location: 2, length: 4), in: text) == 3)
    }

    @Test func theLastIndentIsTheOneReturnAddsAtTheEnd() {
        let tabs = CodeIndent(usesSpaces: false, width: 4)
        let spaces = CodeIndent(usesSpaces: true, width: 4)
        let cases: [(CodeIndent, String, Int)] = [
            (tabs, "\t\t", 1), (tabs, "  \t", 1), (tabs, "", 0),
            // Spaces in a file with the setting on tabs: back to where a tab would have started.
            (tabs, "    ", 4), (tabs, "      ", 2), (tabs, "\t  ", 2),
            (spaces, "        ", 4), (spaces, "      ", 4), (spaces, "  ", 2), (spaces, "\t", 1), (spaces, "\t    ", 4),
        ]
        for (indent, written, length) in cases {
            let text = written as NSString
            #expect(indent.lastIndent(of: NSRange(location: 0, length: text.length), in: text) == length, "\(written.debugDescription)")
        }
        // In a later line.
        let text = "x\n  \ty" as NSString
        #expect(tabs.lastIndent(of: NSRange(location: 2, length: 3), in: text) == 1)
    }
}
