import DatabaseDriver
import Foundation
import MySQLDriver
import PostgresDriver
import SQLServerDriver
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

/// An editor's SQL is read a part at a time, and has the colors that reading
/// all of it gives.
@Suite struct SQLPartSyntaxTests {
    enum Server: CaseIterable {
        case postgres, mysql, sqlServer

        var dialect: SQLDialect {
            switch self {
            case .postgres: .postgres
            case .mysql: .mysql
            case .sqlServer: .sqlServer
            }
        }
    }

    /// Counts what is read.
    private struct Counted: PartSyntax {
        final class Reads { var parts = 0 }
        let syntax: SQLPartSyntax
        let reads = Reads()

        func read(
            _ part: Range<Int>, of units: [UInt16], after state: SQLPartSyntax.State?
        ) -> (tokens: [CodeToken], end: SQLPartSyntax.State, looked: Int) {
            reads.parts += 1
            return syntax.read(part, of: units, after: state)
        }
    }

    private func finish(_ document: CodeDocument) { while !document.isUpToDate { _ = document.update(within: .zero) } }

    private func tokens(_ document: CodeDocument) -> [[CodeToken]] { (0..<document.count).map(document.tokens(of:)) }

    private func whole(_ text: String, _ dialect: SQLDialect) -> [[CodeToken]] {
        let document = CodeDocument(text, syntax: .byText(SQLSyntax(dialect: dialect, marksMacroValues: true)))
        finish(document)
        return tokens(document)
    }

    private static let pieces = [
        "'", "\"", "`", "[", "]", "''", "\\", "/*", "*/", "--", "-- ", "#", "@", "@a ", "#t ", "E'", "N'", "(", ")", ",", ";", ";\n", ".", "::",
        ":", ":=", "=", "$", "$1", "$$", "$$", "$$\n", "$a$", "$a$", "$b$", "$A", "1", "1e", "0x", " ", "\n", "\n", "\n", "\n\n", "\r", "\r\n", "\u{2028}",
        "\u{85}", "é😀", "{$a}", "{", "}", "x", "e", "name ", "text", " text ", "int ", "int\n", "date\n", "time ", "with ", "zone\n", "not null", "default\n",
        "as ", "as\n", "as $$", "returns ", "setof\n", "convert(", "declare @x ", "select ", "begin\n", "end", "end;\n", "loop\n", "do ", "do $$\n",
        "language ", "language\n", "sql", "plpgsql", "'sql'", "\"plpgsql\"", "language plpgsql", "language python;\n",
        "create ", "or replace ", "function ", "procedure\n", "create function f() as $$\n", "create function f(a int)\nreturns text as $a$\n",
        "$$ language sql;\n", "$a$ language 'plpgsql';\n", "-- int\n", "/* x\ny */",
    ]

    @Test(arguments: Server.allCases, 0..<6) func editsLeaveWhatReadingItAllGives(server: Server, seed: UInt64) {
        var numbers = SeededNumbers(state: seed &* 7919 &+ 13)
        for _ in 0..<60 {
            var text = (0..<Int.random(in: 0...45, using: &numbers)).map { _ in Self.pieces.randomElement(using: &numbers)! }.joined() as NSString
            let document = CodeDocument(text as String, syntax: .byPart(SQLPartSyntax(dialect: server.dialect, marksMacroValues: true)))
            for _ in 0..<20 {
                let start = Int.random(in: 0...text.length, using: &numbers)
                var range = NSRange(location: start, length: Int.random(in: 0...min(12, text.length - start), using: &numbers))
                if Bool.random(using: &numbers) { range.length = 0 }
                let new = range.length > 0 && Bool.random(using: &numbers) ? "" : Self.pieces.randomElement(using: &numbers)!
                let before = text
                text = text.replacingCharacters(in: range, with: new) as NSString
                document.edit(range, with: new)
                // Several edits can come before a read.
                if Int.random(in: 0..<4, using: &numbers) == 0 { continue }
                finish(document)
                let expected = whole(text as String, server.dialect)
                guard tokens(document) == expected else {
                    Issue.record("\(server): \(new.debugDescription) for \(range) in \((before as String).debugDescription)\n\(zip(tokens(document), expected).enumerated().filter { $1.0 != $1.1 })")
                    return
                }
                // What a typed character would be part of is as in the whole text too.
                let at = Int.random(in: 0...text.length, using: &numbers)
                // Not in a `$$`: that would end a body elsewhere, which is not looked into.
                if text.substring(to: at).contains(/\$\w*$/), text.substring(from: at).contains(/^\w*\$/) { continue }
                let typed = ["'", "(", "[", "\"", "`", "$"].randomElement(using: &numbers)!
                let all = CodeDocument(text as String, syntax: .byText(SQLSyntax(dialect: server.dialect, marksMacroValues: true)))
                #expect(
                    document.place(of: typed, at: at) == all.place(of: typed, at: at),
                    "\(server): \(typed) at \(at) in \((text as String).debugDescription)")
            }
        }
    }

    /// A line that names a type, or opens a function's body, can depend on the lines after it.
    @Test func anEditBelowALineCanChangeIt() {
        func check(_ text: String, _ part: String, _ new: String, line: Int, from old: CodeToken.Kind?, to kind: CodeToken.Kind?) {
            let document = CodeDocument(text, syntax: .byPart(SQLPartSyntax(dialect: .postgres)))
            finish(document)
            #expect(document.tokens(of: line).last?.kind == old)
            document.edit((text as NSString).range(of: part), with: new)
            #expect(document.update(within: .seconds(1)).contains(line))
            #expect(document.tokens(of: line).last?.kind == kind)
        }
        check("a text\n-- b\n\n, c", ", c", "c", line: 0, from: .typeName, to: nil)
        check("a text\n-- b\n\nc", "c", ", c", line: 0, from: nil, to: .typeName)
        check("a text\n-- b", "-- b", "b", line: 0, from: .typeName, to: nil)
        check("a text\n--b", "--", "- -", line: 0, from: .typeName, to: nil)
        let function = "create function f() returns int as $$\nbegin\n$$\nlanguage plpgsql;"
        check(function, "plpgsql", "python", line: 1, from: .keyword, to: .string)
        check(function.replacing("plpgsql", with: "python"), "python", "sql", line: 1, from: .string, to: .keyword)
    }

    @Test(arguments: Server.allCases) func aKeyHasOnlyItsOwnLineRead(server: Server) {
        let line = "insert into t (a, b) values (1, 'x'); -- y\n"
        let counted = Counted(syntax: SQLPartSyntax(dialect: server.dialect))
        let document = CodeDocument(String(repeating: line, count: 2000), syntax: .byPart(counted))
        finish(document)
        for typed in ["x", " ", "(", ";"] {
            counted.reads.parts = 0
            document.edit(NSRange(location: 1000 * line.utf16.count + 11, length: 0), with: typed)
            #expect(document.update(within: .zero) == [1000])
            #expect(document.isUpToDate && counted.reads.parts <= 3)
        }
    }

    /// In the body of a function whose language comes after it, the line that
    /// opens it is read too, and the lines in between are not.
    @Test func aKeyInABodyDoesNotHaveAllOfItRead() {
        let counted = Counted(syntax: SQLPartSyntax(dialect: .postgres))
        let body = String(repeating: "  x := 1;\n", count: 2000)
        let document = CodeDocument("create function f() returns int as $$\n\(body)$$ language plpgsql;\n", syntax: .byPart(counted))
        finish(document)
        counted.reads.parts = 0
        document.edit(NSRange(location: document.range(of: 1000).location + 2, length: 0), with: "y")
        #expect(document.update(within: .zero) == [1000])
        #expect(document.isUpToDate && counted.reads.parts <= 3)
    }

    /// A comment opened at the top goes over everything, in parts.
    @Test func whatChangesAllOfALongTextIsReadInParts() {
        let text = String(repeating: "select 'a' from t;\n", count: 5000)
        let document = CodeDocument(text, syntax: .byPart(SQLPartSyntax(dialect: .sqlServer)))
        finish(document)
        document.edit(NSRange(location: 0, length: 0), with: "/*")
        let first = document.update(within: .zero)
        #expect(!document.isUpToDate && first.count > 1000 && first.count < 2000)
        finish(document)
        #expect(document.tokens(of: 4999).map(\.kind) == [.comment])
    }
}
