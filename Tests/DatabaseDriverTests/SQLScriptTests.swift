@testable import DatabaseDriver
import Testing

@Suite struct SQLScriptTests {
    private let postgres = SQLDialect(keywords: [], hasDollarQuotedStrings: true)
    private let mysql = SQLDialect(
        keywords: [], identifierQuotes: [.init("`", "`")], stringQuotes: ["'", "\""], stringsUseBackslashEscapes: true,
        lineCommentStarts: ["-- ", "#"])

    private func texts(_ sql: String, _ dialect: SQLDialect) -> [String] {
        SQLScript.statements(in: sql, dialect: dialect).map(\.text)
    }

    @Test func splitsOnlyBetweenStatements() {
        #expect(texts("select 1; select 2;", postgres) == ["select 1", " select 2"])
        #expect(texts("select ';' /* ; */, \";\"; select $a$;$a$", postgres) == ["select ';' /* ; */, \";\"", " select $a$;$a$"])
        #expect(texts("create rule r as on insert to t do also (delete from a; delete from b); select 1", postgres).count == 2)
        #expect(texts("select 'it\\'s;'; select `;`", mysql) == ["select 'it\\'s;'", " select `;`"])
        #expect(texts("  ;; -- nothing\n", postgres) == [])
        #expect(texts("'a';", postgres) == ["'a'"])
    }

    @Test func aCommentIsAStatementOnlyWhereMySQLRunsIt() {
        #expect(texts("select 1; -- done", postgres) == ["select 1; -- done"])
        #expect(texts("/*!40101 set names utf8 */; select 1", mysql) == ["/*!40101 set names utf8 */", " select 1"])
    }

    @Test func offsetsCountCodePoints() {
        #expect(SQLScript.statements(in: "select '😀';select 2", dialect: postgres).map(\.offset) == [0, 11])
    }

    @Test func aBodyWithoutQuotesIsNeverCut() {
        let atomic = "create function f() returns int begin atomic select 1; select case when true then 1 end as end; end"
        #expect(texts(atomic + "; select 2", postgres) == [atomic, " select 2"])

        let routine = "create definer=`a`@`b` procedure p() begin if x then select 1; end if; end; select 2"
        let found = SQLScript.statements(in: "select 1;" + routine, dialect: mysql)
        #expect(found.map(\.text) == ["select 1", routine])
        #expect(found.map(\.isRest) == [false, true])
        #expect(texts("create table event (begin int); select 1", mysql).count == 2)
        #expect(texts("begin; select 1; commit", mysql).count == 3)
    }

    @Test func aStatementsRangeIsItsOwnTextAndItsSemicolon() {
        func own(_ sql: String, _ dialect: SQLDialect) -> [String] {
            SQLScript.statements(in: sql, dialect: dialect).map {
                String(decoding: Array(sql.utf16)[$0.range], as: UTF16.self)
            }
        }
        #expect(own("-- 😀\nselect 1 ; /* b */ select ';' -- c\n", postgres) == ["select 1 ;", "select ';'"])
        #expect(own("select 1; -- done;\n", postgres) == ["select 1;"])
        #expect(own(" /*!40101 set names utf8 */ ;\n/*!50000 select */ 1 -- x", mysql)
            == ["/*!40101 set names utf8 */ ;", "/*!50000 select */ 1"])
    }

    @Test func aRestIsOneRoutineOnlyWhereItSurelyEndsWithIt() {
        func isOne(_ sql: String) -> Bool? { SQLScript.statements(in: sql, dialect: mysql).last?.isOneRoutine }
        let routine = "create procedure p() begin if x then select 1; end if; begin select 2; end; end"
        #expect(isOne(routine) == true)
        #expect(isOne("select 1; " + routine + ";\n-- done") == true)
        #expect(isOne("create procedure p() a: begin select 1; end a;") == true)
        #expect(isOne("create procedure p() if x then select 1; end if") == true)
        #expect(isOne(routine + "; drop table t") == false)
        #expect(isOne(routine + "; /*!50000 drop table t */") == false)
        #expect(isOne(routine + "; select 1 end") == false)
        #expect(isOne(routine + "; " + routine) == false)
        #expect(isOne("create procedure p() begin select 1;") == false)
        #expect(isOne("select 1") == false)
    }
}
