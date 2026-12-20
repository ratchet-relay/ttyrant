import Foundation
import Testing
import TTYrantKit

@Suite struct CodeHighlighterTests {
    /// Each token's text and kind, in order.
    private func read(_ line: String, _ language: CodeLanguage, state: inout CodeTokenizer.State)
        -> [(String, CodeToken.Kind)]
    {
        let units = Array(line.utf16)
        return CodeTokenizer.tokens(in: line, language: language, state: &state).map { token in
            let range = token.range.location..<(token.range.location + token.range.length)
            return (String(decoding: units[range], as: UTF16.self), token.kind)
        }
    }

    private func read(_ line: String, _ language: CodeLanguage) -> [(String, CodeToken.Kind)] {
        var state = CodeTokenizer.State.code
        return read(line, language, state: &state)
    }

    @Test func languagesComeFromTheFileName() {
        #expect(CodeLanguage.forPath("Sources/App/Main.swift") == .swift)
        #expect(CodeLanguage.forPath("lib/thing.PY") == .python)
        #expect(CodeLanguage.forPath("Makefile") == .make)
        #expect(CodeLanguage.forPath("docker/Dockerfile") == .shell)
        #expect(CodeLanguage.forPath("README.md") == nil)
        #expect(CodeLanguage.forPath("LICENSE") == nil)
    }

    @Test func swiftLine() {
        let tokens = read(#"let name: String = "a \"b\"" // note"#, .swift)
        #expect(tokens.map(\.0) == ["let", "String", #""a \"b\"""#, "// note"])
        #expect(tokens.map(\.1) == [.keyword, .typeName, .string, .comment])
        #expect(read("@MainActor var x = 0x1F + 1.5e-3", .swift).map(\.1) == [.keyword, .keyword, .number, .number])
        // ALL_CAPS is no type.
        #expect(read("MAX_SIZE", .swift).isEmpty)
    }

    @Test func commentsAndStringsRunAcrossLines() {
        var state = CodeTokenizer.State.code
        #expect(read("x = 1 /* open", .c, state: &state).last?.1 == .comment)
        #expect(state == .blockComment)
        #expect(read("still */ int y;", .c, state: &state).map(\.0) == ["still */", "int"])
        #expect(state == .code)

        #expect(read(#"doc = """start"#, .python, state: &state).last?.0 == #""""start"#)
        #expect(state == .string(0))
        #expect(read(#"end""" if x"#, .python, state: &state).map(\.1) == [.string, .keyword])

        // A single-line string ends with its line.
        #expect(read(#"s = "open"#, .javaScript, state: &state).last?.1 == .string)
        #expect(state == .code)
    }

    @Test func preprocessorAndCaseInsensitiveKeywords() {
        #expect(read("#include <stdio.h>", .c).first?.0 == "#include")
        #expect(read("SELECT id FROM users", .sql).map(\.1) == [.keyword, .keyword])
    }

    @Test func diffSidesAreReadApart() {
        // A comment opened on a deleted line does not color the added one.
        let output = Data(
            """
            diff --git a/a.c b/a.c
            --- a/a.c
            +++ b/a.c
            @@ -1,2 +1,2 @@
            -/* old
            +int x;
             */ int y;

            """.utf8)
        let diff = GitDiff(output)
        let tokens = diff.tokens(in: .c)
        let added = diff.lines.first { $0.kind == .added }!
        #expect(tokens[added.id]?.map(\.kind) == [.typeName])
        let deleted = diff.lines.first { $0.kind == .deleted }!
        #expect(tokens[deleted.id]?.map(\.kind) == [.comment])
    }
}
