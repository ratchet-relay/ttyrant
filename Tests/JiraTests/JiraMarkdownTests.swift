import Foundation
import PluginKit
import Testing
@testable import jira

@Suite struct JiraMarkdownTests {
    private func content(_ markdown: String) -> [JSON] {
        guard case .array(let content)? = JiraMarkdown.document(markdown)["content"] else { return [] }
        return content
    }

    /// What Jira's document reads as, when it is read back.
    private func read(_ markdown: String) -> String { JiraDocument.markdown(JiraMarkdown.document(markdown)) }

    @Test func aDocumentHasItsParagraphsAndLines() {
        #expect(
            JiraMarkdown.document("One\ntwo\n\nThree") == [
                "type": "doc", "version": 1,
                "content": [
                    ["type": "paragraph", "content": [["type": "text", "text": "One"], ["type": "hardBreak"], ["type": "text", "text": "two"]]],
                    ["type": "paragraph", "content": [["type": "text", "text": "Three"]]],
                ],
            ])
    }

    @Test func marksInALine() {
        #expect(
            content("a **b** *c* _d_ ~~e~~ `f*g*`") == [
                [
                    "type": "paragraph",
                    "content": [
                        ["type": "text", "text": "a "], ["type": "text", "text": "b", "marks": [["type": "strong"]]],
                        ["type": "text", "text": " "], ["type": "text", "text": "c", "marks": [["type": "em"]]],
                        ["type": "text", "text": " "], ["type": "text", "text": "d", "marks": [["type": "em"]]],
                        ["type": "text", "text": " "], ["type": "text", "text": "e", "marks": [["type": "strike"]]],
                        ["type": "text", "text": " "], ["type": "text", "text": "f*g*", "marks": [["type": "code"]]],
                    ],
                ]
            ])
        #expect(
            content("**a *b***") == [
                [
                    "type": "paragraph",
                    "content": [
                        ["type": "text", "text": "a ", "marks": [["type": "strong"]]],
                        ["type": "text", "text": "b", "marks": [["type": "strong"], ["type": "em"]]],
                    ],
                ]
            ])
    }

    @Test func whatIsNoMarkStaysAsTyped() {
        for text in ["snake_case_name and 2 * 3 * 4", "a * b", "an open ** and ` and [x](", #"C:\dir"#, "[x](javascript:alert(1))"] {
            #expect(content(text) == [["type": "paragraph", "content": [["type": "text", "text": .string(text)]]]])
        }
        #expect(content(#"\*not\* \_so\_"#) == [["type": "paragraph", "content": [["type": "text", "text": "*not* _so_"]]]])
    }

    @Test func links() {
        let link: JSON = ["type": "link", "attrs": ["href": "https://example.com/a"]]
        #expect(
            content("See [the *page*](https://example.com/a), or https://example.com/a.") == [
                [
                    "type": "paragraph",
                    "content": [
                        ["type": "text", "text": "See "], ["type": "text", "text": "the ", "marks": [link]],
                        ["type": "text", "text": "page", "marks": [link, ["type": "em"]]], ["type": "text", "text": ", or "],
                        ["type": "text", "text": "https://example.com/a", "marks": [link]], ["type": "text", "text": "."],
                    ],
                ]
            ])
    }

    @Test func blocks() {
        let markdown = """
            # Title

            - one
            - two `x`
            1. first
            2. second

            > quoted
            > more

            ---
            ```swift
            let a = *b*

            ```
            """
        func item(_ content: JSON...) -> JSON { ["type": "listItem", "content": [["type": "paragraph", "content": .array(content)]]] }
        #expect(
            content(markdown) == [
                ["type": "heading", "attrs": ["level": 1], "content": [["type": "text", "text": "Title"]]],
                [
                    "type": "bulletList",
                    "content": [
                        item(["type": "text", "text": "one"]),
                        item(["type": "text", "text": "two "], ["type": "text", "text": "x", "marks": [["type": "code"]]]),
                    ],
                ],
                ["type": "orderedList", "content": [item(["type": "text", "text": "first"]), item(["type": "text", "text": "second"])]],
                [
                    "type": "blockquote",
                    "content": [
                        [
                            "type": "paragraph",
                            "content": [["type": "text", "text": "quoted"], ["type": "hardBreak"], ["type": "text", "text": "more"]],
                        ]
                    ],
                ],
                ["type": "rule"],
                ["type": "codeBlock", "attrs": ["language": "swift"], "content": [["type": "text", "text": "let a = *b*\n"]]],
            ])
    }

    @Test func tasksAreAListOfTheirOwn() {
        /// Without the names, which are new each time.
        func unnamed(_ node: JSON) -> JSON {
            guard case .object(var fields) = node else { return node }
            if case .object(var attrs)? = fields["attrs"] {
                attrs["localId"] = nil
                fields["attrs"] = .object(attrs)
            }
            if case .array(let children)? = fields["content"] { fields["content"] = .array(children.map(unnamed)) }
            return .object(fields)
        }
        let found = content("- [ ] one\n- [x] two *done*\n- three")
        #expect(
            found.map(unnamed) == [
                [
                    "type": "taskList", "attrs": [:],
                    "content": [
                        ["type": "taskItem", "attrs": ["state": "TODO"], "content": [["type": "text", "text": "one"]]],
                        [
                            "type": "taskItem", "attrs": ["state": "DONE"],
                            "content": [["type": "text", "text": "two "], ["type": "text", "text": "done", "marks": [["type": "em"]]]],
                        ],
                    ],
                ],
                ["type": "bulletList", "content": [["type": "listItem", "content": [["type": "paragraph", "content": [["type": "text", "text": "three"]]]]]]],
            ])
        // Jira wants each list and each task named, and no two alike.
        let tasks = found[0]
        var names = [tasks["attrs"]?["localId"]?.text]
        if case .array(let items)? = tasks["content"] { names += items.map { $0["attrs"]?["localId"]?.text } }
        #expect(names.count == 3 && Set(names.compactMap { $0 }).count == 3)
        #expect(read("- [x] done\n- [ ] open") == "- [x] done\n- [ ] open")
    }

    @Test func noTextIsEverEmpty() {
        // The format allows no empty text, and Jira refuses a document that has one.
        func texts(_ node: JSON) -> [String] {
            var found = node["text"]?.text.map { [$0] } ?? []
            if case .array(let children)? = node["content"] { found += children.flatMap(texts) }
            return found
        }
        for markdown in ["```\n```", "#  ", "- \n-", "****", "``", "> ", "[](https://example.com)", "a\n\n\n\nb", "~~~~", "* * *", "- [ ] ", "- [x]"] {
            #expect(!texts(JiraMarkdown.document(markdown)).contains(""), "\(markdown)")
        }
        #expect(content("```\n```") == [["type": "codeBlock"]])
    }

    @Test func whatWasWrittenReadsBackTheSame() {
        for markdown in [
            "Plain text.", "A **bold** and *slanted* word, and `code`.", "[A link](https://example.com/page)",
            "# Title\n\nText\n\n- one\n- two\n\n1. first\n2. second", "> quoted", "```swift\nlet a = 1\n```",
        ] {
            #expect(read(markdown) == markdown)
        }
    }
}
