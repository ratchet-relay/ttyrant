import Foundation
import PluginKit
import Testing
@testable import jira

@Suite struct JiraDocumentTests {
    private func markdown(_ content: String) throws -> String {
        JiraDocument.markdown(try JSONDecoder().decode(JSON.self, from: Data(#"{"type":"doc","content":[\#(content)]}"#.utf8)))
    }
    private static func text(_ text: String, _ marks: String = "") -> String {
        #"{"type":"text","text":"\#(text)"\#(marks.isEmpty ? "" : ",\"marks\":[\(marks)]")}"#
    }
    private static func paragraph(_ content: String...) -> String {
        #"{"type":"paragraph","content":[\#(content.joined(separator: ","))]}"#
    }

    @Test func textAndItsMarks() throws {
        let strong = #"{"type":"strong"}"#
        #expect(try markdown(Self.paragraph(Self.text("a "), Self.text(" bold ", strong), Self.text("b"))) == "a  **bold** b")
        #expect(try markdown(Self.paragraph(Self.text("x`y", #"{"type":"code"}"#))) == "``x`y``")
        #expect(
            try markdown(Self.paragraph(Self.text("here", #"{"type":"link","attrs":{"href":"https://example.com/a(b)"}}"#)))
                == "[here](https://example.com/a%28b%29)")
        #expect(try markdown(Self.paragraph(Self.text("no", #"{"type":"link","attrs":{"href":"ttyrant://command?x"}}"#))) == "no")
    }

    @Test func textIsNotTakenForMarkdown() throws {
        #expect(try markdown(Self.paragraph(Self.text("a*b_c <b> [x]"))) == #"a\*b\_c \<b\> \[x\]"#)
        #expect(try markdown(Self.paragraph(Self.text("# no"))) == "\\# no")
        #expect(try markdown(Self.paragraph(Self.text("1. no"))) == #"1\. no"#)
        #expect(try markdown(Self.paragraph(Self.text("- no"))) == #"\- no"#)
    }

    @Test func whatStandsInALine() throws {
        let line = Self.paragraph(
            #"{"type":"mention","attrs":{"id":"1","text":"@Dana Smith"}}"#, #"{"type":"hardBreak"}"#,
            #"{"type":"inlineCard","attrs":{"url":"https://example.com/x"}}"#, Self.text(" "),
            #"{"type":"date","attrs":{"timestamp":"1766620800000"}}"#, #"{"type":"hardBreak"}"#)
        #expect(try markdown(line) == "@Dana Smith\\\n[https://example.com/x](https://example.com/x) 2025-12-25")
    }

    @Test func listsInLists() throws {
        func item(_ content: String) -> String { #"{"type":"listItem","content":[\#(content)]}"# }
        let inner = #"{"type":"bulletList","content":[\#(item(Self.paragraph(Self.text("in"))))]}"#
        let list = #"{"type":"orderedList","attrs":{"order":3},"content":[\#(item(Self.paragraph(Self.text("one")) + "," + inner)),\#(item(Self.paragraph(Self.text("two"))))]}"#
        #expect(try markdown(list) == "3. one\n   - in\n4. two")
        let tasks = #"{"type":"taskList","content":[{"type":"taskItem","attrs":{"state":"DONE"},"content":[\#(Self.text("a"))]},{"type":"taskItem","attrs":{"state":"TODO"},"content":[\#(Self.text("b"))]}]}"#
        #expect(try markdown(tasks) == "- [x] a\n- [ ] b")
    }

    @Test func blocks() throws {
        #expect(try markdown(#"{"type":"heading","attrs":{"level":2},"content":[\#(Self.text("T"))]},\#(Self.paragraph(Self.text("p")))"#) == "## T\n\np")
        #expect(try markdown(#"{"type":"codeBlock","attrs":{"language":"swift"},"content":[\#(Self.text("a*b\\n```"))]}"#) == "````swift\na*b\n```\n````")
        #expect(try markdown(#"{"type":"panel","content":[\#(Self.paragraph(Self.text("a"))),\#(Self.paragraph(Self.text("b")))]}"#) == "> a\n>\n> b")
        #expect(try markdown(#"{"type":"mediaSingle","content":[{"type":"media","attrs":{"alt":"a.png"}}]}"#) == "*Attachment: a.png*")
        #expect(try markdown(#"{"type":"notKnown","content":[\#(Self.paragraph(Self.text("kept")))]}"#) == "kept")
    }

    @Test func aTable() throws {
        func cell(_ type: String, _ text: String) -> String { #"{"type":"\#(type)","content":[\#(Self.paragraph(Self.text(text)))]}"# }
        func row(_ cells: String...) -> String { #"{"type":"tableRow","content":[\#(cells.joined(separator: ","))]}"# }
        let table = #"{"type":"table","content":[\#(row(cell("tableHeader", "A"), cell("tableHeader", "B"))),\#(row(cell("tableCell", "1|2")))]}"#
        #expect(try markdown(table) == "| A | B |\n| --- | --- |\n| 1\\|2 |  |")
    }
}
