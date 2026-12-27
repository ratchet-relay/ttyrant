import Foundation
import PluginKit
import Testing
@testable import jira

@Suite struct JiraMarkdownTests {
    private func content(_ markdown: String) -> [JSON] {
        guard case .array(let content)? = JiraMarkdown.document(markdown)["content"] else { return [] }
        return content
    }

    /// The first block's texts in a line, each with its marks before it: `code:x`, `link,em:x`.
    private func shape(_ markdown: String) -> [String] {
        guard case .array(let nodes)? = content(markdown).first?["content"] else { return [] }
        // Texts that follow each other with the same marks are one to the reader.
        var found: [(marks: String, text: String)] = []
        for node in nodes {
            var marks: [String] = []
            if case .array(let all)? = node["marks"] { marks = all.compactMap { $0["type"]?.text } }
            let text = node["text"]?.text ?? "<\(node["type"]?.text ?? "?")>"
            let key = marks.joined(separator: ",")
            if let last = found.last, last.marks == key, node["type"] == "text" {
                found[found.count - 1].text += text
            } else {
                found.append((key, text))
            }
        }
        return found.map { $0.marks.isEmpty ? $0.text : "\($0.marks):\($0.text)" }
    }

    /// Every kind of node under one, with those in it.
    private func kinds(_ node: JSON) -> [String] {
        guard case .array(let children)? = node["content"] else { return [] }
        return children.flatMap { [$0["type"]?.text ?? "?"] + kinds($0) }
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
        for text in [
            "snake_case_name and 2 * 3 * 4", "a * b", "an open ** and ` and [x](", #"C:\dir"#, "[x](javascript:alert(1))",
            "a ** b ** c", "2 ** 3 ** 4", "array[0] and [1]", "<b>bold</b> & co",
        ] {
            #expect(shape(text) == [text], "\(text)")
        }
        #expect(shape(#"\*not\* \_so\_"#) == ["*not* _so_"])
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

    // MARK: What a review found in the parser this had of its own

    @Test func aLineSeparatorEndsALineAndNothingElse() {
        // Control-Return in a text view. It once kept the plugin busy forever.
        #expect(kinds(JiraMarkdown.document("> a\u{2028}b")) == ["blockquote", "paragraph", "text", "hardBreak", "text"])
        #expect(kinds(JiraMarkdown.document("a\u{2029}b\rc\u{0085}d\u{000C}e")).filter { $0 == "paragraph" }.count == 2)
    }

    @Test func aQuoteAndAnItemHoldOnlyWhatTheFormatAllows() {
        let allowed: Set = ["paragraph", "bulletList", "orderedList", "listItem", "codeBlock", "text", "hardBreak"]
        for markdown in [
            "> # Title", "> ---", "> - [ ] task\n> - [x] done", "> > nested\n> > more\n>\n> reply", "> | a | b |\n> |---|---|\n> | c | d |",
            "- # Title\n- > quoted\n- ---\n- | a |\n  |---|\n  | b |", "> 1. one\n>    - [ ] under\n> ```\n> code\n> ```", "> <div>x</div>",
        ] {
            let document = JiraMarkdown.document(markdown)
            guard case .array(let top)? = document["content"], let first = top.first else {
                Issue.record("\(markdown) is empty")
                continue
            }
            #expect(Set(kinds(first)).subtracting(allowed).isEmpty, "\(markdown): \(kinds(first))")
            #expect(!kinds(first).isEmpty, "\(markdown)")
        }
        // A task under a quote keeps its box as text, and one in a list of its own is a task.
        #expect(read("> - [x] done") == #"> - \[x\] done"#)
        #expect(kinds(JiraMarkdown.document("- [ ] a\n  - [x] b")) == ["taskList", "taskItem", "text", "taskList", "taskItem", "text"])
        // An item with nothing before its list still begins with a paragraph.
        #expect(kinds(JiraMarkdown.document("- - a")).prefix(3) == ["bulletList", "listItem", "paragraph"])
    }

    @Test func aBracketThatIsNoLinkTakesNothingWithIt() {
        #expect(shape("array[0] is wrong, see [docs](https://example.com)") == ["array[0] is wrong, see ", "link:docs"])
        #expect(shape("[1] see [the page](https://example.com)") == ["[1] see ", "link:the page"])
    }

    @Test func aFenceWithMoreThanAWordIsStillAFence() {
        for first in ["```js title=\"a.js\"", "```{r}", "```diff --git", "~~~ js", "````js"] {
            let markdown = "\(first)\nlet a = *b*\n\(first.prefix { $0 == "`" || $0 == "~" })\n\nafter *this*"
            let document = JiraMarkdown.document(markdown)
            #expect(kinds(document) == ["codeBlock", "text", "paragraph", "text", "text"], "\(first)")
            #expect(content(markdown)[0]["content"] == [["type": "text", "text": "let a = *b*"]], "\(first)")
        }
        #expect(content("```js title=\"a.js\"\nx\n```")[0]["attrs"] == ["language": "js"])
        #expect(content("```{r}\nx\n```")[0]["attrs"] == nil)
    }

    @Test func codeEndsWhereMarkdownEndsIt() {
        // A backslash escapes nothing in code.
        #expect(shape(#"Use `C:\Users\` and `D:\` now"#) == ["Use ", #"code:C:\Users\"#, " and ", #"code:D:\"#, " now"])
        // Code with a backtick in it, and a fence in one line.
        #expect(shape("``a`b``") == ["code:a`b"])
        #expect(shape("```code```") == ["code:code"])
    }

    @Test func aMarkIsNotEndedByOneInCodeOrAnAddress() {
        #expect(shape("use *.txt or `*.md`") == ["use *.txt or ", "code:*.md"])
        #expect(shape("a *b and [text](https://example.com/a*b)") == ["a *b and ", "link:text"])
        #expect(content("[text](https://example.com/a*b)")[0]["content"]?.decodedMarks == ["https://example.com/a*b"])
    }

    @Test func tablesAndPictures() {
        #expect(
            kinds(JiraMarkdown.document("| a | b |\n|---|---|\n| c | `d` |"))
                == ["table", "tableRow", "tableHeader", "paragraph", "text", "tableHeader", "paragraph", "text",
                    "tableRow", "tableCell", "paragraph", "text", "tableCell", "paragraph", "text"])
        #expect(shape("![a cat](https://example.com/cat.png)") == ["link:a cat"])
        #expect(content("3. three\n4. four")[0]["attrs"] == ["order": 3])
    }

    // MARK: Depth, which the parser has no end to by itself

    /// How deep the lists of a document are in each other.
    private func depth(_ node: JSON) -> Int {
        guard case .array(let children)? = node["content"] else { return 0 }
        let isList = ["bulletList", "orderedList", "taskList"].contains(node["type"]?.text ?? "")
        return (isList ? 1 : 0) + (children.map(depth).max() ?? 0)
    }

    @Test(.timeLimit(.minutes(1))) func aTextThousandsOfLevelsDeepIsRead() async {
        func repeated(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }
        // Each of these ends the plugin when it is read on a thread as it comes.
        let quotes = await JiraMarkdown.comment(repeated("> ", 20000) + "x")
        #expect(kinds(quotes) == ["blockquote", "paragraph", "text"])
        let marks = await JiraMarkdown.comment(repeated("*a ", 3000) + "x" + repeated(" a*", 3000))
        #expect(kinds(marks).first == "paragraph" && kinds(marks).count > 3000)
        let lists = await JiraMarkdown.comment((0..<400).map { repeated("  ", $0) + "- x" }.joined(separator: "\n"))
        #expect(depth(lists) == 6 && kinds(lists).filter { $0 == "listItem" }.count == 400)
        let tasks = await JiraMarkdown.comment((0..<400).map { repeated("  ", $0) + "- [ ] x" }.joined(separator: "\n"))
        #expect(depth(tasks) == 6 && kinds(tasks).filter { $0 == "taskItem" }.count == 400)
    }

    @Test(.timeLimit(.minutes(1))) func aTextThatCouldBeTooDeepGoesAsTyped() async {
        let deep = String(repeating: "*a ", count: JiraMarkdown.mostMarks + 1) + "\nsecond line\n\n# not a heading"
        let document = await JiraMarkdown.comment(deep)
        #expect(kinds(document) == ["paragraph", "text", "hardBreak", "text", "paragraph", "text"])
        #expect(document["content"]?.decodedTexts.last == "# not a heading")
        // What is no mark of a level does not count: a long log in a fence stays code.
        let log = "```\n" + String(repeating: "at com.example.Thing.run(Thing.java:12) - done.\n", count: 20000) + "```"
        #expect(kinds(await JiraMarkdown.comment(log)) == ["codeBlock", "text"])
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

extension JSON {
    /// The texts of the last node of an array.
    fileprivate var decodedTexts: [String] {
        guard case .array(let nodes) = self, case .array(let inside)? = nodes.last?["content"] else { return [] }
        return inside.compactMap { $0["text"]?.text }
    }

    /// The addresses of the links among an array of nodes.
    fileprivate var decodedMarks: [String] {
        guard case .array(let nodes) = self else { return [] }
        return nodes.flatMap { node -> [String] in
            guard case .array(let marks)? = node["marks"] else { return [] }
            return marks.compactMap { $0["attrs"]?["href"]?.text }
        }
    }
}
