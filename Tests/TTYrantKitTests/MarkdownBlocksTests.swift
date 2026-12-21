import Testing
@testable import TTYrantKit

@Suite struct MarkdownBlocksTests {
    private func plain(_ text: String) -> [MarkdownRun] { [MarkdownRun(text)] }

    @Test func readsWhatClaudeWritesAtTheEndOfATurn() {
        let text = """
            I reset **the scratch** worktree, all in `~/scratch`:

            | Change | File | Staged? |
            |---|:---:|---:|
            | Javadoc line added | `ratchet-spring/.../Acknowledgment.java` | yes |
            | Renamed | `a\\|b.java` → `c.java` | ~~no~~ yes |
            | Short |

            The build won't compile now,
            but it's only for the UI.

            ```sh
            git -C ../scratch reset --hard
            ```

            ## Next
            - one
              - nested
            - [x] done
            3. third
            > quoted *a bit*
            ---
            """
        let blocks = MarkdownBlock.parse(text)
        #expect(blocks.count == 9)
        #expect(blocks[0] == .paragraph([
            MarkdownRun("I reset "), MarkdownRun("the scratch", isBold: true), MarkdownRun(" worktree, all in "),
            MarkdownRun("~/scratch", isCode: true), MarkdownRun(":"),
        ]))
        guard case .table(let header, let rows, let alignments) = blocks[1] else {
            Issue.record("no table: \(blocks[1])")
            return
        }
        #expect(header == [plain("Change"), plain("File"), plain("Staged?")])
        #expect(alignments == [.leading, .center, .trailing])
        #expect(rows.count == 3)
        #expect(rows[0][1] == [MarkdownRun("ratchet-spring/.../Acknowledgment.java", isCode: true)])
        #expect(rows[1][2] == [MarkdownRun("no", isStruck: true), MarkdownRun(" yes")])
        #expect(rows[2] == [plain("Short"), [], []])
        #expect(blocks[2] == .paragraph(plain("The build won't compile now,\nbut it's only for the UI.")))
        #expect(blocks[3] == .code(language: "sh", text: "git -C ../scratch reset --hard"))
        #expect(blocks[4] == .heading(level: 2, text: plain("Next")))
        #expect(blocks[5] == .list(items: [
            MarkdownItem(blocks: [.paragraph(plain("one")), .list(items: [MarkdownItem(blocks: [.paragraph(plain("nested"))])], start: nil)]),
            MarkdownItem(blocks: [.paragraph(plain("done"))], checked: true),
        ], start: nil))
        #expect(blocks[6] == .list(items: [MarkdownItem(blocks: [.paragraph(plain("third"))])], start: 3))
        #expect(blocks[7] == .quote([.paragraph([MarkdownRun("quoted "), MarkdownRun("a bit", isItalic: true)])]))
        #expect(blocks[8] == .rule)
    }

    @Test func aPreviewFlowsTheBlocksIntoLines() {
        let text = """
            Made **two** changes:

            | Change | File |
            |---|---|
            | Added | `a.java` |

            - [x] tests pass
            1. then

            ```
            make
            ```
            """
        #expect(MarkdownBlock.preview(text) == [
            MarkdownRun("Made "), MarkdownRun("two", isBold: true), MarkdownRun(" changes:"), MarkdownRun("\n"),
            MarkdownRun("Change"), MarkdownRun(" · "), MarkdownRun("File"), MarkdownRun("\n"),
            MarkdownRun("Added"), MarkdownRun(" · "), MarkdownRun("a.java", isCode: true), MarkdownRun("\n"),
            MarkdownRun("☑ "), MarkdownRun("tests pass"), MarkdownRun("\n"),
            MarkdownRun("1. "), MarkdownRun("then"), MarkdownRun("\n"),
            MarkdownRun("make", isCode: true),
        ])
    }

    @Test func plainTextHasNoMarkdownLeftAndQuotesCodeSpans() {
        #expect(MarkdownBlock.plainText("You are now on `main`.") == "You are now on ‘main’.")
        #expect(MarkdownBlock.plainText("**Done**: see [the PR](https://example.com) and ~~old~~ notes")
            == "Done: see the PR and old notes")
        #expect(MarkdownBlock.plainText("| A | B |\n|---|---|\n| `x` | y |\n\n- one\n- two")
            == "A · B\n‘x’ · y\n• one\n• two")
        #expect(MarkdownBlock.plainText("Run:\n\n```\nmake\nmake test\n```") == "Run:\nmake\nmake test")
        #expect(MarkdownBlock.plainText("plain words") == "plain words")
    }

    @Test func linksKeepWhereTheyGo() {
        #expect(MarkdownBlock.parse("See [the PR](https://example.com/pr).") == [.paragraph([
            MarkdownRun("See "), MarkdownRun("the PR", link: "https://example.com/pr"), MarkdownRun("."),
        ])])
    }
}
