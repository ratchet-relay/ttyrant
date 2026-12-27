@testable import DatabaseDriver
import Testing

@Suite struct SQLRoutineCodeTests {
    private let postgres = SQLDialect(
        keywords: ["begin", "create", "do", "end", "function", "language", "select"], hasDollarQuotedStrings: true,
        bodyLanguages: [.init("plpgsql", keywords: ["loop"]), .init("sql")], blockCommentsNest: true)
    private let mysql = SQLDialect(
        keywords: ["create", "procedure", "declare"], unreservedKeywords: ["begin", "end"],
        identifierQuotes: [.init("`", "`")], stringQuotes: ["'", "\""], stringsUseBackslashEscapes: true,
        lineCommentStarts: ["-- ", "#"])

    /// The answer for a `begin` written after `before` and followed by
    /// `after`, which is the same where the word starts and where it ends.
    private func isRoutines(_ before: String, _ dialect: SQLDialect, begin: String = "begin", after: String = "") -> Bool {
        let sql = before + begin + after
        let start = before.utf16.count
        let atStart = SQLScript.isRoutineCode(at: start, in: sql, dialect: dialect)
        let atEnd = SQLScript.isRoutineCode(at: start + begin.utf16.count, in: sql, dialect: dialect)
        #expect(atStart == atEnd, "\(sql)")
        return atStart
    }

    @Test func aBeginThatStartsATransactionIsNoRoutines() {
        for dialect in [postgres, mysql] {
            #expect(!isRoutines("", dialect))
            #expect(!isRoutines("", dialect, after: ";\ninsert into t values (1);\ncommit;"))
            #expect(!isRoutines("select 1;\n", dialect))
            #expect(!isRoutines("select 1;\n-- then\n  ", dialect, after: ";"))
            #expect(!isRoutines("create table t (a int);\n", dialect))
            #expect(!isRoutines("insert into t values (1);\ncommit;\n", dialect, after: ";"))
        }
    }

    @Test func aBeginInADollarQuotedBodyIsTheRoutines() {
        #expect(isRoutines("create function f() returns int language plpgsql as $$\n", postgres))
        #expect(isRoutines("create or replace procedure p() as $body$\n", postgres, after: "\nend\n$body$ language plpgsql;"))
        #expect(isRoutines("do $$ ", postgres))
        #expect(isRoutines("do language plpgsql $$ ", postgres, after: " end $$;"))
        #expect(isRoutines("select 1;\ncreate function f() returns int as $$\ndeclare x int;\n", postgres))
    }

    @Test func theLanguageMayBeNamedAfterABodyThatIsNotFinishedAtThePlace() {
        // The text before the place names no language yet.
        #expect(isRoutines("create function f() returns int as $$\n", postgres, after: "\n return 1;\nend\n$$ language plpgsql;"))
        #expect(isRoutines("create function f() returns int as $$\n", postgres, after: "\n return 1;\nend\n$$ language sql;"))
    }

    @Test func aBeginFurtherIntoABodyIsTheRoutinesToo() {
        let outer = "create function f() returns int language plpgsql as $$\nbegin\n  x := 1;\n  if x = 1 then\n    "
        #expect(isRoutines(outer, postgres))
        #expect(isRoutines("do $$ begin begin null; end; ", postgres))
        // A routine made inside a block.
        #expect(isRoutines("do $$ begin create function g() returns int as $f$ ", postgres))
    }

    @Test func aBeginAfterABodyHasClosedStartsATransaction() {
        let function = "create function f() returns int language plpgsql as $$\nbegin\n return 1;\nend $$;\n"
        #expect(!isRoutines(function, postgres))
        #expect(!isRoutines("do $$ begin null; end $$;\n", postgres))
        #expect(!isRoutines("do $a$ begin null; end $a$; select $$ $$;", postgres))
    }

    @Test func aDollarQuotedStringThatIsNoBodyHoldsNoRoutine() {
        #expect(!isRoutines("select $$ ", postgres))
        #expect(!isRoutines("select 1; select $tag$ a; ", postgres))
        // A string inside a body is still a string.
        #expect(!SQLTokenizer.endsInBody(Array("do $$ begin execute $q$ select ".utf16), dialect: postgres))
        #expect(SQLTokenizer.endsInBody(Array("do $$ begin execute $q$ select $q$; ".utf16), dialect: postgres))
        // MySQL has no such strings.
        #expect(!SQLTokenizer.endsInBody(Array("do $$ ".utf16), dialect: mysql))
    }

    @Test func aBodyInALanguageThatIsNotReadIsNoCodeToTheTokenizer() {
        #expect(!SQLTokenizer.endsInBody(Array("create function f() returns int language plpython3u as $$ ".utf16), dialect: postgres))
        #expect(SQLTokenizer.endsInBody(Array("create function f() returns int language sql as $$ ".utf16), dialect: postgres))
        #expect(SQLTokenizer.endsInBody(Array("create function f() returns int as $$ ".utf16), dialect: postgres))
    }

    @Test func aBeginAtomicIsTheRoutines() {
        #expect(isRoutines("create function f() returns int ", postgres, after: " atomic"))
        #expect(isRoutines("create function f() returns int ", postgres, after: " atomic select 1; end;"))
        #expect(!isRoutines("create function f() returns int begin atomic select 1; end;\n", postgres))
    }

    @Test func aBeginInARoutineWithoutQuotesIsTheRoutines() {
        #expect(isRoutines("create procedure p()\n", mysql))
        #expect(isRoutines("create procedure p()\nbegin\n  declare x int;\n  ", mysql))
        #expect(isRoutines("create definer=`a`@`b` function f() returns int deterministic\n", mysql))
        #expect(isRoutines("create trigger t before insert on a for each row\n", mysql))
        #expect(isRoutines("create event e on schedule every 1 day do\n", mysql))
        #expect(isRoutines("alter event e do\n", mysql))
        #expect(isRoutines("select 1;\ncreate procedure p()\n", mysql, after: "\n  select 1;\nend"))
    }

    @Test func aBeginAfterAStatementThatMakesNoRoutineStartsATransaction() {
        #expect(!isRoutines("create table t (a int);\n", mysql))
        #expect(!isRoutines("create table event (procedure int);\n", mysql))
        #expect(!isRoutines("create procedure p() select 1;\n", mysql))
        #expect(!isRoutines("select 'create procedure p()'; -- create function\n", mysql))
    }

    @Test func caseDoesNotCount() {
        #expect(isRoutines("CREATE PROCEDURE p()\n", mysql, begin: "BEGIN"))
        #expect(isRoutines("Create Function f() Returns int As $$\n", postgres, begin: "Begin"))
        #expect(isRoutines("DO $$ ", postgres, begin: "BEGIN"))
        #expect(!isRoutines("SELECT 1;\n", postgres, begin: "BEGIN"))
    }

    /// Wrong, and accepted: where such code ends is not known.
    @Test func afterARoutineWithoutQuotesEveryBeginCountsAsItsOwn() {
        #expect(isRoutines("create procedure p()\nbegin\n  select 1;\nend;\n", mysql))
    }

    /// Wrong, and accepted: the text is not valid SQL until the semicolon is there.
    @Test func aBeginAfterARoutineWithNoSemicolonCountsAsItsOwn() {
        #expect(isRoutines("create function f() returns int as $$ select 1 $$ language sql\n", postgres))
        #expect(!isRoutines("create function f() returns int as $$ select 1 $$ language sql;\n", postgres))
    }

    @Test func anyPlaceIsAnswered() {
        let texts = [
            "", "begin", "do $$ begin", "select 'begin", "select \"begin", "-- begin", "/* begin", "select $a$ 😀 begin",
            "create procedure p() begin select '😀'; end", "$", "$$", ";",
        ]
        for dialect in [postgres, mysql] {
            for sql in texts {
                for location in -2...(sql.utf16.count + 2) {
                    _ = SQLScript.isRoutineCode(at: location, in: sql, dialect: dialect)
                }
            }
            #expect(!SQLScript.isRoutineCode(at: 0, in: "create procedure p() begin", dialect: dialect))
            #expect(!SQLScript.isRoutineCode(at: 99, in: "select 1", dialect: dialect))
            #expect(!SQLScript.isRoutineCode(at: -1, in: "do $$ begin", dialect: dialect))
        }
        #expect(SQLScript.isRoutineCode(at: 99, in: "do $$ begin", dialect: postgres))
        #expect(SQLScript.isRoutineCode(at: 99, in: "create procedure p() begin", dialect: mysql))
    }
}
