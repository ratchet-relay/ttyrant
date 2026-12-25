import AppKit
import DatabaseDriver
import MySQLDriver
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

@Suite struct SQLTokenizerTests {
    /// Each token as its kind and its text.
    private func tokens(_ text: String, _ dialect: SQLDialect = .postgres) -> [String] {
        SQLTokenizer.tokens(in: text, dialect: dialect).map { token in
            "\(token.kind):\((text as NSString).substring(with: token.range))"
        }
    }

    /// In MySQL `"` quotes a string, backticks quote a name, backslashes
    /// escape, and `#` and `-- ` start comments while `--` alone does not.
    @Test func theMySQLDialectsStringsNamesAndComments() {
        #expect(
            tokens(#"select "it\"s", 'a''b', `select` # note"#, .mysql)
                == ["keyword:select", #"string:"it\"s""#, "string:'a''b'", "quotedIdentifier:`select`", "comment:# note"])
        #expect(tokens("select 1 -- note\nselect 2--1", .mysql) == [
            "keyword:select", "number:1", "comment:-- note", "keyword:select", "number:2", "number:1",
        ])
        #expect(QueryText.identifier("select", in: .mysql) == "`select`")
        #expect(QueryText.preview(schema: nil, table: "Orders", in: .mysql) == "select * from `Orders`;")
    }

    @Test func keywordsInAnyCaseAndNotPlainNames() {
        #expect(tokens("SELECT id FROM users where Active") == ["keyword:SELECT", "keyword:FROM", "keyword:where"])
    }

    /// Only the type names, in order.
    private func types(_ text: String) -> [String] {
        tokens(text).filter { $0.hasPrefix("typeName:") }.map { String($0.dropFirst("typeName:".count)) }
    }

    @Test func unreservedKeywordsAreColoredButNeedNoQuotes() {
        #expect(tokens("create or replace function f() returns void language sql immutable")
            .filter { $0.hasPrefix("keyword:") }
            == ["keyword:create", "keyword:or", "keyword:replace", "keyword:function", "keyword:returns", "keyword:language",
                "keyword:immutable"])
        #expect(QueryText.identifier("returns", in: .postgres) == "returns")
        #expect(QueryText.identifier("select", in: .postgres) == "\"select\"")
        // Words that are column names as often as keywords stay plain.
        #expect(tokens("select type, data, level from events") == ["keyword:select", "keyword:from"])
    }

    @Test func typeNamesWhereATypeGoes() {
        #expect(types("create table t (id bigint primary key, name text not null, born date, \"Odd\" varchar(20))")
            == ["bigint", "text", "date", "varchar"])
        #expect(types("select x::int, y::timestamp with time zone, cast(z as numeric)") ==
            ["int", "timestamp", "time", "zone", "numeric"])
        #expect(types("create function f(a int, b double precision) returns setof text") == ["int", "double", "precision", "text"])
        #expect(types("alter table t alter column c type character varying(10), add column d jsonb[]")
            == ["character", "varying", "jsonb"])
    }

    @Test func typeNamesThatAreColumnsStayPlain() {
        #expect(types("select name, date, text from t where name = 'x' order by date") == [])
        #expect(types("insert into t (name, date) values ('a', now())") == [])
        #expect(types("select n as name from t") == [])
        #expect(types("select 'int' -- name text") == [])
    }

    @Test func stringsWithDoubledQuotes() {
        #expect(tokens("select 'it''s', 'x'") == ["keyword:select", "string:'it''s'", "string:'x'"])
    }

    @Test func anEscapeStringTakesBackslashes() {
        #expect(tokens(#"select E'a\'b', e'c'"#) == ["keyword:select", #"string:E'a\'b'"#, "string:e'c'"])
        // `type'...'` is a name and then a plain string, not an escape string.
        #expect(tokens(#"select date'x\'"#).contains(#"string:'x\'"#))
    }

    @Test func dollarQuotedStringsAndParameters() {
        let sql = "select $1, $$it's$$, $fn$ body $$ inside $fn$ from t"
        #expect(tokens(sql) == [
            "keyword:select", "parameter:$1", "string:$$it's$$", "string:$fn$ body $$ inside $fn$", "keyword:from",
        ])
    }

    /// As the editor colors it, with the code of functions and blocks opened.
    private func colored(_ text: String, _ dialect: SQLDialect = .postgres) -> [String] {
        SQLTokenizer.tokens(in: text, dialect: dialect, opensBodies: true).map { token in
            "\(token.kind):\((text as NSString).substring(with: token.range))"
        }
    }

    @Test func aFunctionsBodyIsColoredAsCode() {
        let head = "create function shop.f() returns trigger language plpgsql as "
        let body = """

            declare n integer := 1; "Odd" text;
            begin -- it's
              if tg_op = 'UPDATE' then perform g($1); elsif n > 2 then null; end if;
            end;

            """
        let inside = [
            "keyword:declare", "typeName:integer", "number:1", "quotedIdentifier:\"Odd\"", "typeName:text",
            "keyword:begin", "comment:-- it's", "keyword:if", "string:'UPDATE'", "keyword:then", "keyword:perform",
            "parameter:$1", "keyword:elsif", "number:2", "keyword:then", "keyword:null", "keyword:end", "keyword:if",
            "keyword:end",
        ]
        let before = tokens(head)
        #expect(colored(head + "$fn$" + body + "$fn$;") == before + ["string:$fn$"] + inside + ["string:$fn$"])
        // Not closed yet.
        #expect(colored(head + "$fn$" + body) == before + ["string:$fn$"] + inside)
        // To the rest of the app it is one string.
        #expect(tokens(head + "$fn$" + body + "$fn$;") == before + ["string:$fn$" + body + "$fn$"])
    }

    @Test func proceduresAndBlocksAreCodeToo() {
        let opened = ["string:$$", "keyword:perform", "number:1", "string:$$"]
        for sql in [
            "create or replace procedure p() as $$perform 1$$ language plpgsql;",
            "create procedure p() language 'plpgsql' as $$perform 1$$",
            "create function p(language text) returns int as $$perform 1$$ language \"plpgsql\"",
            "do $$perform 1$$;",
            "do language plpgsql $$perform 1$$",
            "do $$perform 1$$ language 'plpgsql'; create function f() as '' language c",
        ] {
            #expect(colored(sql).joined(separator: " ").contains(opened.joined(separator: " ")), "\(sql)")
        }
        // PL/pgSQL's own words are plain names in SQL, in a body or out of one.
        #expect(colored("create function f() language sql as $$select perform$$").suffix(3)
            == ["string:$$", "keyword:select", "string:$$"])
        #expect(colored("select perform") == ["keyword:select"])
    }

    @Test func otherDollarQuotedStringsStayStrings() {
        #expect(colored("select $$select 1$$ as x") == ["keyword:select", "string:$$select 1$$", "keyword:as"])
        for sql in [
            "create function f() language plpython3u as $$return 1$$",
            "create function f() as $$return 1$$ language plpython3u; do $$begin$$",
            "do language plperl $$return 1$$",
            "comment on function f() is $$return 1$$",
            "create function f(a text default $$return 1$$) language sql as ''",
        ] {
            #expect(colored(sql).contains("string:$$return 1$$"), "\(sql)")
        }
    }

    /// A string in a body stays one, and a function made in a block is opened.
    @Test func dollarQuotesInsideABody() {
        #expect(colored("do $do$ execute $q$select 1$q$; $do$") == [
            "keyword:do", "string:$do$", "keyword:execute", "string:$q$select 1$q$", "string:$do$",
        ])
        let nested = "do $do$ begin create function f() returns int language sql as $f$select 1$f$; end $do$"
        #expect(colored(nested).suffix(6) == [
            "string:$f$", "keyword:select", "number:1", "string:$f$", "keyword:end", "string:$do$",
        ])
    }

    @Test func aMySQLRoutineIsAsItWas() {
        let sql = "create function f(a int) returns int deterministic begin return a; end"
        #expect(colored(sql, .mysql) == tokens(sql, .mysql))
    }

    /// Each word is looked up once in a text, whatever its case, and again in a body, where more are keywords.
    @Test func aWordMetBeforeIsReadTheSame() {
        let names = (0..<2_000).map { "name\($0)" }.joined(separator: ", ")
        #expect(tokens("select \(names) from t; SELECT \(names) From t")
            == ["keyword:select", "keyword:from", "keyword:SELECT", "keyword:From"])
        let body = "do $$ LOOP raise $$;"
        let read = ["keyword:do", "string:$$", "keyword:LOOP", "keyword:raise", "string:$$"]
        #expect(colored("loop raise; \(body) Loop raise; \(body)") == read + read)
        // Letters past ASCII have cases too: the first of these is the Kelvin sign.
        #expect(tokens("\u{212A}ey KEY \u{212A}EY É é") == ["keyword:\u{212A}ey", "keyword:KEY", "keyword:\u{212A}EY"])
    }

    @Test func commentsLineAndNestedBlock() {
        #expect(tokens("select 1 -- the end\nfrom") == ["keyword:select", "number:1", "comment:-- the end", "keyword:from"])
        #expect(tokens("/* a /* b */ c */ select") == ["comment:/* a /* b */ c */", "keyword:select"])
    }

    @Test func numbersButNotDigitsInNames() {
        #expect(tokens("select 42, 3.14, .5, 1e-3, 0xFF, 1_000, t2") == [
            "keyword:select", "number:42", "number:3.14", "number:.5", "number:1e-3", "number:0xFF", "number:1_000",
        ])
    }

    @Test func quotedIdentifiersWithDoubledQuotes() {
        #expect(tokens(#"select "Order", "a""b" from x"#) == [
            "keyword:select", #"quotedIdentifier:"Order""#, #"quotedIdentifier:"a""b""#, "keyword:from",
        ])
    }

    /// Typed halfway: the open string or comment runs to the end.
    @Test func unfinishedTextRunsToTheEnd() {
        #expect(tokens("select 'abc") == ["keyword:select", "string:'abc"])
        #expect(tokens("/* select") == ["comment:/* select"])
    }

    /// Ranges count UTF-16 units, as the editor does.
    @Test func rangesCountAsTheEditorDoes() {
        let found = SQLTokenizer.tokens(in: "select '😀' from", dialect: .postgres)
        #expect(found.map(\.range) == [NSRange(location: 0, length: 6), NSRange(location: 7, length: 4),
                                       NSRange(location: 12, length: 4)])
    }

    /// Another database's rules, from data alone: backticks, `#` comments,
    /// backslashes in every string, no dollar quoting.
    @Test func anotherDialectIsOnlyOtherData() {
        let other = SQLDialect(
            keywords: ["select", "from"], identifierQuotes: [.init("`", "`")], stringsUseBackslashEscapes: true,
            lineCommentStarts: ["#", "--"])
        #expect(tokens(#"select `my col`, 'a\'b', $x # note"#, other) == [
            "keyword:select", "quotedIdentifier:`my col`", #"string:'a\'b'"#, "comment:# note",
        ])
        #expect(tokens(#"select "x""#, other) == ["keyword:select"])
    }
}

@MainActor
@Suite struct QueryEditorHighlightTests {
    @Test func theEditorColorsWhatIsTypedAndUndoesOnlyTheTyping() throws {
        let pane = QueryPane(settings: ["text": "select 1"], appearance: Appearance())
        let editor = try #require(pane.keyView as? QueryTextView)
        let colors = try #require(editor.colors)
        let storage = try #require(editor.textStorage)
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == colors.keyword)
        #expect(storage.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor == colors.number)
        // An undo manager comes with a window.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = pane.view
        let undo = try #require(editor.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        editor.setSelectedRange(NSRange(location: 8, length: 0))
        editor.insertText(" -- why", replacementRange: editor.selectedRange())
        undo.endUndoGrouping()
        #expect(storage.attribute(.foregroundColor, at: 10, effectiveRange: nil) as? NSColor == colors.comment)
        undo.undo()
        #expect(editor.string == "select 1")
        // Coloring is no step of its own: one undo took the typing away, and there is nothing left.
        #expect(!undo.canUndo)
    }
}

@Suite struct ErrorMarkTests {
    @Test func anErrorMarksTheWholeNameItPointsInto() {
        let sql = "select * from shop.ordrs where x"
        // Postgres points at the start of the name.
        #expect(QueryText.errorMark(NSRange(location: 14, length: 1), in: sql) == NSRange(location: 14, length: 10))
        #expect(QueryText.errorMark(NSRange(location: 8, length: 1), in: #"select "Ordr" x"#) == NSRange(location: 7, length: 6))
        // Not in a name, such as a stray comma: just that character.
        #expect(QueryText.errorMark(NSRange(location: 6, length: 1), in: "select, 1") == NSRange(location: 6, length: 1))
    }
}

@MainActor
@Suite struct QueryEditorErrorMarkTests {
    @Test func theMarkLeavesTheCursorAndGoesAtTheNextEdit() throws {
        let pane = QueryPane(settings: ["text": "select * from nope"], appearance: Appearance())
        let editor = try #require(pane.keyView as? QueryTextView)
        editor.setSelectedRange(NSRange(location: 18, length: 0))
        editor.markError(NSRange(location: 14, length: 4))
        #expect(editor.selectedRange() == NSRange(location: 18, length: 0))
        #expect(editor.textStorage?.attribute(.underlineStyle, at: 15, effectiveRange: nil) != nil)
        editor.insertText(";", replacementRange: editor.selectedRange())
        #expect(editor.textStorage?.attribute(.underlineStyle, at: 15, effectiveRange: nil) == nil)
    }
}
