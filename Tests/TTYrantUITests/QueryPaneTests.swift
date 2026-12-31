import AppKit
import DatabaseDriver
import Foundation
import SQLServerDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

@Suite struct QueryTextTests {
    @Test func findsTheNamesWrittenBeforeADot() {
        let dialect = SQLDialect.postgres
        #expect(QueryText.qualifiers(in: "select * from rh_garbage.customers limit 10;", dialect: dialect) == ["rh_garbage"])
        #expect(QueryText.qualifiers(in: "select c.id from Sales . orders c join \"Odd \"\"One\"\"\".t on true", dialect: dialect)
            == ["c", "sales", "Odd \"One\""])
        #expect(QueryText.qualifiers(in: "select 'a.b', 1.5 -- x.y\n/* p.q */ from t", dialect: dialect).isEmpty)
        #expect(QueryText.qualifiers(in: "select s.t.* from s.t", dialect: dialect) == ["s", "t"])
    }

    @Test func runsTheSelectionOrElseEverything() throws {
        let text = "select 1;\nselect 2;"
        let all = try #require(QueryText.toRun(text, selection: NSRange(location: 3, length: 0)))
        #expect(all.sql == text && all.offset == 0)
        let part = try #require(QueryText.toRun(text, selection: NSRange(location: 10, length: 9)))
        #expect(part.sql == "select 2;" && part.offset == 10)
        #expect(QueryText.toRun(" \n\t", selection: NSRange()) == nil)
        #expect(QueryText.toRun(text, selection: NSRange(location: 9, length: 1)) == nil)
    }

    /// What runs with the cursor at each `|`, which is not part of the text.
    private func atCursor(_ marked: String, _ dialect: SQLDialect = .postgres) throws -> QueryText.AtCursor? {
        let cursor = (marked as NSString).range(of: "|").location
        try #require(cursor != NSNotFound)
        let text = marked.replacingOccurrences(of: "|", with: "")
        let found = QueryText.atCursor(cursor, in: text, dialect: dialect)
        if case .statement(let sql, let offset, let range) = found {
            #expect((text as NSString).substring(with: NSRange(location: offset, length: (sql as NSString).length)) == sql)
            #expect(NSMaxRange(range) == offset + (sql as NSString).length)
        }
        return found
    }

    private func sql(_ marked: String, _ dialect: SQLDialect = .postgres) throws -> String? {
        guard case .statement(let sql, _, _) = try atCursor(marked, dialect) else { return nil }
        return sql
    }

    @Test(arguments: [
        ("sel|ect 1;\nselect 2;", "select 1;"),
        ("select 1;|\nselect 2;", "select 1;"),
        ("select 1;\n|select 2;", "select 2;"),
        ("select 1;\nselect\n  2\n|from t\nwhere a;\nselect 3", "select\n  2\nfrom t\nwhere a;"),
        // On one line: the one it is in, or that has just ended.
        ("select 1; sel|ect 2;", "select 2;"),
        ("select 1;|select 2;", "select 1;"),
        ("select 1; | select 2;", "select 1;"),
        // In the indentation.
        ("select 1;\n | select 2;", "select 2;"),
        // Between statements: the one before, or the first when there is none.
        ("select 1;\n|\nselect 2;", "select 1;"),
        ("select 1;\n-- ab|out 2\nselect 2;", "select 1;"),
        ("|\n\nselect 1; select 2", "select 1;"),
        ("select 1;\nselect 2 -- the ; end|", "select 2"),
        ("select 1;\nselect 2;\n\n|", "select 2;"),
        // Semicolons that end nothing.
        ("select ';|', \";\" /* ; */, $a$;$a$; select 2", "select ';', \";\" /* ; */, $a$;$a$;"),
        ("select 1; do $$ begin perform 1;| end $$; select 2", "do $$ begin perform 1; end $$;"),
        ("select 1; -- 😀\nselect '😀'|; select 3", "-- 😀\nselect '😀';"),
    ])
    func theStatementAtTheCursorRuns(marked: String, expected: String) throws {
        #expect(try sql(marked) == expected)
    }

    @Test func aCommentBeforeAStatementIsSentButNotPartOfIt() throws {
        let found = try atCursor("select 1;\n/*+ SeqScan(t) */ select| 2;")
        #expect(found == .statement(
            sql: "/*+ SeqScan(t) */ select 2;", offset: 10, range: NSRange(location: 28, length: 9)))
        #expect(try atCursor(" \n|") == nil)
        #expect(try atCursor("-- not|hing") == nil)
    }

    @Test func noPartOfARoutineRunsByItself() throws {
        let atomic = "create function f() returns int begin atomic select 1; select 2; end;"
        #expect(try sql("select 0; " + atomic.replacingOccurrences(of: "1;", with: "1;|") + " select 3") == atomic)

        let routine = "create procedure p() begin select 1; select 2; end;"
        let inside = routine.replacingOccurrences(of: "1;", with: "1;|")
        #expect(try sql("select 0;\n" + inside, .mysql) == routine)
        #expect(try sql(routine + "\n\n|", .mysql) == routine)
        #expect(try atCursor(inside + "\ndrop table t;", .mysql) == .unclear)
        #expect(try atCursor(routine + "\ndrop| table t;", .mysql) == .unclear)
        #expect(try sql("select| 0;\n" + routine + "\ndrop table t;", .mysql) == "select 0;")
        let script = "select 0;\ndelimiter //\ncreate procedure p() begin select 1; sel|ect 2; end //\ndelimiter ;"
        #expect(try atCursor(script, .mysql) == .unclear)
        #expect(try sql("|" + script.replacingOccurrences(of: "|", with: ""), .mysql) == "select 0;")
    }

    /// A script for SQL Server goes in batches. What runs by itself is what semicolons and `GO` lines show the ends of.
    @Test(arguments: [
        ("select| * from orders\nGO\ndelete from orders", "select * from orders"), ("select 1\ngo 5|", "select 1"),
        ("select 1\nGO\ndel|ete from t\ngo", "delete from t"), ("select 1\nGO -- one\n|\nselect 2", "select 1"),
        ("select 1;\nsel|ect 2;", "select 2;"), ("select 1;|\ndelete t", "select 1;"), ("delete t; -- why\nselect| 1", "-- why\nselect 1"),
        (";with a as (select 1 x) sel|ect * from a; delete t", "with a as (select 1 x) select * from a;"),
        ("begin tran; del|ete t; commit", "delete t;"), ("begin transaction;| delete t", "begin transaction;"),
        ("begin try; delete t; end try begin catch throw; end catch; sel|ect 1", "select 1"),
        ("select case when a = 1 then 2 end from t; sel|ect 2", "select 2"), ("begin select 1 as row end; sel|ect 2", "select 2"),
        ("declare @a int = 1; exec| p @a = 1, @b = 'x'; delete t", "exec p @a = 1, @b = 'x';"),
        ("dec|lare @a int = f(1), @b int; select @a", "declare @a int = f(1), @b int;"), ("select 1; select| @@rowcount", "select @@rowcount"),
        ("delete t; in|sert t (a) output inserted.a select a from u union all select 2; delete u", "insert t (a) output inserted.a select a from u union all select 2;"),
        ("merge| t using u on 1 = 1 when matched then update set a = 1 when not matched then insert (a) values (1); delete t",
            "merge t using u on 1 = 1 when matched then update set a = 1 when not matched then insert (a) values (1);"),
        ("insert| into t (is_selected, [select]) select 1, 2", "insert into t (is_selected, [select]) select 1, 2"),
        // All of its batch is the routine's code.
        ("select 1\nGO\ncreate or alter procedure p @a int as\nbegin\ndelete t; sel|ect @a; end\nexec q\nGO\nselect 2",
            "create or alter procedure p @a int as\nbegin\ndelete t; select @a; end\nexec q"),
        ("create view v as select| 1;\nGO\ndrop view v", "create view v as select 1;"), ("drop| view v; create view v as select 1", "drop view v;"),
    ])
    func aStatementOfABatchRunsWhereItsEndsAreClear(marked: String, expected: String) throws {
        #expect(try sql(marked, .sqlServer) == expected)
    }

    @Test(arguments: [
        // A variable lives for its batch.
        "declare @a int = 1; sel|ect @a", "declare @a int = 1; declare| @b int = @a", "declare @a int; exec| @a = p", "declare @a int; exec| p @x = @a",
        "declare @a int; exec| p @a", "declare @a int; sel|ect 1 where 1 in (@a)", "declare @t table (a int); insert| @t select 1",
        // Nothing runs that a condition or a block is around.
        "if @x = 1 delete a; el|se delete b;", "if 1 = 0 begin; delete a; dele|te b; end; select 1", "begin try delete a; del|ete b; end try begin catch; end catch",
        "while 1 = 1 begin; delete| a; end", "begin; begin tran; del|ete a; commit; end", "begin delete a; sel|ect 1",
        "select 1; create view v as sel|ect 1", "select 1; create procedure p as select 1; del|ete t",
        // The `END` of a column closes no block, and one after a column called `row` does.
        "if 1 = 0\nbegin\n create table t (a int, s datetime2 generated always as row start, e datetime2 generated always as row end, period for system_time (s, e));\n delete| from o;\nend",
        "begin\n create table t (a bigint generated always as transaction_id end, b bigint generated always as sequence_number end hidden);\n delete| from o;\nend",
        // Nothing need end the statement before a routine, and all after it is its code.
        "use shop\ncreate procedure purge as\nset nocount on;\ndelete| from orders;", "if object_id('p') is not null drop procedure p\ncreate or alter proc p as select 1;\ndelete| t;",
        "print 'a'\nalter view v as select 1; sel|ect 2",
        // Two of them with no semicolon between.
        "select 1; sel|ect 2 delete t; select 3", "select 1; insert| t values (1) select 2; select 3", "select 1; in|sert t default values select 2",
        "insert| t select 1 select 2;", "insert| t (a) (select 1) select 2;", "merge| t using u on 1 = 1 when matched then delete",
    ])
    func aPartOfABatchThatNeedsTheRestHasToBeSelected(script: String) throws {
        #expect(try atCursor(script, .sqlServer) == .partOfBatch)
    }

    @Test func aBatchThatIsNotPlainlyOneStatementHasToBeSelected() throws {
        let dialect = SQLDialect.sqlServer
        for script in [
            "if @x = 1 begin delete a; del|ete b; end",
            "sel|ect 1 /* a\n*/ GO\ndelete t",
        ] { #expect(try atCursor(script, dialect) == .partOfBatch, "\(script)") }
        for script in ["select| 1\nfrom go_t;", "sel|ect 'a\nGO\n'", "sel|ect 1 -- a\n/*\nGO\n*/"] {
            #expect(try sql(script, dialect) != nil, "\(script)")
        }
        #expect(try sql("select| 1\nGO") != nil)
        // Nothing need stand between two statements, and the second is not to run unseen.
        for script in [
            "sel|ect * from orders\n\ndelete from orders where id = 5", "select 1\ndel|ete t", "set nocount on\ndelete| t", "sp_help|\ndrop table t",
            "in|sert t values (1)\nexec p", "insert t select 1\nexec| p", "insert t exec p\nexec| q", "exec| p\nexec q", "upd|ate t set a = 1\nupdate u set a = 1",
            "with a as (select 1 x) select| * from a\ntruncate table t", "if @x = 1 pr|int 'a'\ndelete t", "if @x = 1 delete a\ndel|ete b",
            "grant select on t to u\ngrant| insert on t to u", "alter index i on t rebuild\ndrop| table t", "declare @x int = 1\ndelete| t where i = @x",
            "merge t using u on 1 = 1 when matched then delete\ndelete| u", "alter table t drop column a\ndrop| table t",
        ] { #expect(try atCursor(script, dialect) == .partOfBatch, "\(script)") }
        for script in [
            "with a as (select 1 x) delete| from a", "exec| p 'delete'", "drop| table if exists a, b", "truncate| table t", "set| nocount on",
            "create| trigger r on t after insert, update as delete u drop table v", "select| [delete], 'drop' from t -- exec p",
            "create| table t (a int references u on delete cascade)", "insert| t values (1), (2)", "insert| t (a) values (1)",
        ] { #expect(try sql(script, dialect) != nil, "\(script)") }
    }

    /// One statement, or harmless, but it takes knowing where a statement ends to say so.
    @Test(arguments: [
        "insert| t exec p", "select| 1\nselect 2", "declare @x int = 1\nselect| @x",
        "select| * from a inner merge join b on 1 = 1", "grant| select, insert on t to u",
        "alter| table t drop column a", "alter| table t add constraint c foreign key (a) references u (a) on delete cascade", "alter| table t set (lock_escalation = auto)",
        "if @x = 1 dele|te a", "if @x = 1 delete a else sel|ect 1", "declare| c cursor for select a from t for update", "bulk| insert t from 'x'",
        "drop| table a\nif exists (select 1 from t) print 'a'", "select| 1\ndisable trigger all on t", "select| 1 as rows\nfetch next from c into @x", "sel|ect 1\nset nocount on",
    ])
    func whatIsNotPlainlyOneStatementHasToBeSelected(script: String) throws {
        #expect(try atCursor(script, .sqlServer) == .partOfBatch)
        let text = script.replacingOccurrences(of: "|", with: "")
        #expect(QueryText.toRun(text, selection: NSRange(location: 0, length: text.utf16.count))?.sql == text)
    }

    /// The other way around: what is at the cursor only reads, and what would run with it does not.
    @Test(arguments: [
        "delete from orders where id = 5\n\nsel|ect * from orders", "update t set a = 1\nselect| 1", "update t set a = 1\nset| nocount on", "truncate table t\nselect| 1",
        "drop table t\nselect| 1", "insert t values (1)\nselect| 1", "insert t select 1\nselect| 1", "insert t (a) (select 1)\nselect| 1", "insert t exec p\nselect| 1",
        "insert t select 1 union all select 2\nselect| 1", "merge t using u on 1 = 1 when matched then update set a = 1\nselect| 1", "exec p\nselect| 1", "exec p\nprint| 'a'",
        "sp_rename 'a', 'b'\nselect| * from b", "[dbo].[p] 1\nselect| 1", "with a as (select 1 x) delete from a\nselect| 1", "if @x = 1 delete a\nselect| 1",
        "create table t (a int)\nselect| * from t", "alter table t drop column a\nset| nocount on", "alter database d set recovery simple\nset| nocount on",
        "update statistics t\nset| nocount on", "grant select on t to u\nselect| 1", "dbcc checkident (t, reseed, 0)\nselect| 1", "select * into n from t\nselect| * from n",
        "sel|ect 1\nselect * into n from t", "sel|ect * from orders\n\nrollback", "sel|ect * from orders\ncommit tran", "rollback\nselect| 1", "commit\nselect| 1",
        "begin tran\nselect| 1", "sel|ect 1\nbegin transaction", "sel|ect 1\nsave tran a", "if @x = 1 rollback\nselect| 1",
        "alter table t nocheck constraint all\nselect| * from t", "alter table t with check check constraint all\nselect| 1", "alter table t disable trigger all\nselect| 1",
        "sel|ect * from t\nif @@rowcount = 0 print 'none' else delete from t", "sel|ect 1\nif @x = 1 print 'a' else begin delete t end",
        "sel|ect * from sys.conversation_endpoints\nend conversation '6F9619FF-8B86-D011-B42D-00C04FC964FF' with cleanup",
        "sel|ect 1\nadd signature to p by certificate c", "sel|ect 1\nadd counter signature to p by certificate c",
        "alter table t add a int\nadd signature to p by certif|icate c", "sel|ect 1 from t\nadd sensitivity classification to t.a with (label = 'x')",
        // Nothing need stand between a name, a string or a number and the next word either.
        "sel|ect * from [orders]delete from [orders]", "sel|ect * from dbo.[orders]delete from t", "sel|ect * from \"orders\"delete from t",
        "sel|ect * from t where a = 'x'delete from t", "sel|ect * from t where a = 1delete from t", "sel|ect 1.delete from t", "sel|ect.5delete from t",
        "sel|ect 1edelete from t", "sel|ect 0x1insert t values (1)", "sel|ect $1exec('x')", "sel|ect $ -1.5exec('x')", "sel|ect €1exec('x')", "sel|ect €delete from t",
        "[p]del|ete from t",
    ])
    func aQueryDoesNotRunWithAChangeBesideIt(script: String) throws {
        #expect(try atCursor(script, .sqlServer) == .partOfBatch)
    }

    @Test(arguments: [
        "with a as (select 1 x) update| a set x = 2", "update| t set a = 1 from t join u on t.i = u.i", "delete| t output deleted.i into @d where i = 1",
        "begin| tran", "comm|it tran a", "sel|ect * into n from t union all select * from u", "sp_help| 't'", "sel|ect all a from t",
        "select| a from t order by a offset 0 rows fetch next 5 rows only", "select| a from t union select b from u except select c from v", "update| statistics t",
        "alter| table t add a int", "alter| table t add signature int, [add] int", "alter| table t add sensitivity int", "end| conversation @h", "add| signature to p by certificate c",
        "select| case a when 1 then 2 end from t", "select| t.enable, u.[delete], [x].send, t1.a from t", "select| $action, a1delete, @1delete from t",
        "insert| t select * from u", "with a as (select 1 x) insert| t select * from a", "merge| t using u on 1 = 1 when matched then delete;",
    ])
    func oneStatementThatChangesSomethingStillRuns(script: String) throws {
        #expect(try sql(script, .sqlServer) != nil)
    }

    @Test func theEndOfATransactionLeavesTheTopOfAQuery() {
        for end in ["commit", "rollback tran"] {
            #expect(QueryText.rowCap(for: "select top 5000 * from t\n" + end, dialect: .sqlServer, rowLimit: 1_000, maxRows: 100_000).count == 5_000)
        }
    }

    @Test func anErrorsLineIsTheEditors() {
        let error = DatabaseError(kind: .query, message: "no", position: 8)
        #expect(QueryText.describe(error, in: "select x", after: "select '😀';\n\n") == "no\nAt line 3, column 8.")
        #expect(QueryText.describe(error, in: "select x", after: "select 1; ") == "no\nAt line 1, column 18.")
    }

    /// The database counts code points from 1; the editor counts UTF-16 units from 0.
    @Test func anErrorPositionPointsAtItsCharacterInTheEditor() {
        let sql = "select '😀', bad"
        // `b` is the 14th code point; the emoji before it is two UTF-16 units.
        #expect(QueryText.errorRange(position: 14, in: sql, offset: 0) == NSRange(location: 14, length: 1))
        #expect(QueryText.errorRange(position: 9, in: sql, offset: 5) == NSRange(location: 13, length: 2))
        #expect(QueryText.errorRange(position: 0, in: sql, offset: 0) == nil)
        #expect(QueryText.errorRange(position: 99, in: sql, offset: 0) == nil)
        #expect(QueryText.lineAndColumn(12, in: "select\n  from x").map { [$0.0, $0.1] } == [2, 5])
    }

    /// All in the order the server sent it, each count where it came.
    @Test func whatARunSaidIsInOrder() {
        var rows = QueryResult(columns: [.init(name: "a", typeName: "int")], rows: [["1"], ["2"]])
        rows.messages = [.init(text: "before"), .init(text: "after"), .init(level: .error, text: "second", position: 6)]
        rows.messagesBefore = 1
        var only = QueryResult(status: "Done")
        only.messages = [.init(text: "last")]
        only.messagesBefore = 1
        let results = [QueryResult(status: "3 rows affected", rowsAffected: 3), rows, only]
        #expect(RunMessages(results, sql: "ab\ncdef", after: "é\n").lines == [
            .init(kind: .count, text: "3 rows affected"), .init(kind: .message, text: "before"), .init(kind: .count, text: "2 rows"),
            .init(kind: .message, text: "after"),
            .init(kind: .error, text: "second\nAt line 3, column 3.", place: NSRange(location: 7, length: 1)),
            .init(kind: .message, text: "last"),
        ])
        // The run's own error is where it came, or last when all came before it.
        var error = DatabaseError(kind: .query, message: "first", resultsBefore: results)
        func texts() -> [String] { RunMessages(results, error: error, sql: "x", after: "").lines.map(\.text) }
        for (place, index) in [(0, 0), (1, 1), (2, 2), (3, 3), (5, 5), (nil, 6)] {
            error.place = place
            #expect(texts().firstIndex(of: "first") == index && texts().count == 7, "\(place ?? -1)")
        }
    }

    private func footer(_ result: QueryResult, cap: RowCap, elapsed: Duration, messages: [ServerMessage] = []) -> String {
        QueryText.line(QueryText.footer(result, cap: cap, elapsed: elapsed, messages: messages))
    }

    private func footer(_ error: DatabaseError, in sql: String, after before: String, messages: [ServerMessage] = []) -> String {
        QueryText.line(QueryText.footer(error, in: sql, after: before, messages: messages))
    }

    @Test func theFooterSaysWhatCameBack() {
        let rows = QueryResult(columns: [.init(name: "a", typeName: "int4")], rows: [["1"]], status: "SELECT 1")
        let byDefault = RowCap(count: 10, reason: .byDefault(maxRows: 100))
        #expect(footer(rows, cap: byDefault, elapsed: .milliseconds(12)) == "1 row · 12 ms")
        var cut = rows
        cut.rows = Array(repeating: ["1"], count: 10)
        cut.isCutShort = true
        #expect(
            footer(cut, cap: byDefault, elapsed: .seconds(2))
                == "10 rows, stopped at the default of 10; end the query in a LIMIT to see up to 100 · 2.00 s")
        #expect(
            footer(cut, cap: RowCap(count: 10, reason: .maximum), elapsed: .seconds(2))
                .hasPrefix("10 rows, stopped at the maximum of 10, set in Settings, Databases"))
        cut.skippedRest = true
        #expect(
            footer(cut, cap: RowCap(count: 10, reason: .query), elapsed: .seconds(2))
                == "Statements after it did not run · 10 rows, stopped at the query's LIMIT of 10 · 2.00 s")
        let update = QueryResult(columns: [], rows: [], status: "UPDATE 3", rowsAffected: 3)
        #expect(footer(update, cap: byDefault, elapsed: .milliseconds(1500)) == "UPDATE 3 · 1.50 s")

        // What the server said is only counted, but for what must not be missed, which is first.
        var said = [ServerMessage(text: "one\ntwo"), .init(text: "three"), .init(level: .warning, text: "w"), .init(level: .error, text: "e")]
        #expect(footer(rows, cap: byDefault, elapsed: .milliseconds(1500), messages: said) == "1 row · 1.50 s · 2 messages, 1 warning, 1 error")
        said = [said[0], .init(level: .warning, text: "long", notice: "Left open"), .init(level: .warning, text: "long", notice: "Left open")]
        #expect(footer(rows, cap: byDefault, elapsed: .milliseconds(1500), messages: said) == "Left open · 1 row · 1.50 s · 1 message")
        #expect(QueryText.footer(rows, cap: byDefault, elapsed: .zero, messages: said).map(\.kind) == [.notice, .plain, .plain, .plain])
        // An error is one line too: the rest of it is with the messages.
        var failed = DatabaseError(kind: .query, message: "oops\n  more", detail: "d", hint: "h", position: 1)
        #expect(footer(failed, in: "x", after: "a\n") == "oops · more Line 2")
        failed.rolledBackBefore = true
        #expect(footer(failed, in: "x", after: "", messages: said) == "Earlier statements rolled back · Left open · oops · more Line 1 · 1 message")
        #expect(footer(DatabaseError(kind: .canceled, message: "x", position: 1), in: "x", after: "") == "Canceled.")
        var stopped = QueryResult(columns: [.init(name: "a", typeName: "int")], rows: [["1"]], isCutShort: true)
        stopped.mayHaveSkippedRest = true
        #expect(footer(stopped, cap: byDefault, elapsed: .seconds(2)).hasPrefix("Statements after it may not have run · 1 row"))
    }

    @Test func anExplicitLimitSetsTheRowCapUpToTheMaximum() {
        func cap(_ sql: String, rowLimit: Int = 1_000, maxRows: Int = 100_000) -> RowCap {
            QueryText.rowCap(for: sql, dialect: .postgres, rowLimit: rowLimit, maxRows: maxRows)
        }
        let byDefault = RowCap(count: 1_000, reason: .byDefault(maxRows: 100_000))
        #expect(cap("select * from customers limit 2000") == RowCap(count: 2_000, reason: .query))
        #expect(cap("select * from customers\nLIMIT 2000 offset 10;\n") == RowCap(count: 2_000, reason: .query))
        #expect(cap("select * from customers offset 10 limit 2000") == RowCap(count: 2_000, reason: .query))
        #expect(cap("select * from customers") == byDefault)
        #expect(cap("select * from customers offset 10") == byDefault)
        #expect(cap("select * from (select * from customers limit 2000) c") == byDefault)
        #expect(cap("select 1; select * from customers limit 2000") == byDefault)
        #expect(cap("select * from customers -- limit 2000") == byDefault)
        #expect(cap("select * from customers limit 500000") == RowCap(count: 100_000, reason: .maximum))
        #expect(cap("select * from customers limit all") == RowCap(count: 100_000, reason: .maximum))
        #expect(cap("select * from customers limit 99999999999999999999") == RowCap(count: 100_000, reason: .maximum))
        #expect(cap("select * from customers", rowLimit: 5_000, maxRows: 2_000) == RowCap(count: 2_000, reason: .maximum))
    }

    @Test func aTopSetsTheRowCapForSQLServer() {
        func cap(_ sql: String) -> RowCap { QueryText.rowCap(for: sql, dialect: .sqlServer, rowLimit: 1_000, maxRows: 100_000) }
        let byDefault = RowCap(count: 1_000, reason: .byDefault(maxRows: 100_000), isTop: true)
        let asked = RowCap(count: 2_000, reason: .query, isTop: true), all = RowCap(count: 100_000, reason: .maximum, isTop: true)
        for sql in [
            "select top 2000 * from t", "SELECT DISTINCT TOP (2000) a from t;\nGO", "with c as (select top 5 a from t) select top 2000 * from c",
            "select a from t order by a offset 0 rows fetch next 2000 rows only", "select a from t union all select b from u order by 1 offset 5 rows fetch first (2000) rows only option (recompile)",
            "select top 2000[top] from t", "select top 2000 [top], 'select' from t -- select top 5", ";with c as (select 1 a) select top 2000 * from c",
        ] { #expect(cap(sql) == asked, "\(sql)") }
        for sql in ["select top 500000 * from t", "select top 10 percent * from t", "select top (@n) * from t", "select top 5 with ties * from t order by a", "select top (10 + 5) a from t"] {
            #expect(cap(sql) == all, "\(sql)")
        }
        for sql in [
            "select * from t", "select * from (select top 5 * from t) x", "select top 2000 * from t union all select * from u", "select top 5 * from t; select * from u",
            "select top 5 * from t\nselect * from u", "select top 10 * from t\nGO\nexec sp_helpindex 't'\nGO", "select top 1 @id = id from t\nexec sp_report @id",
            "select top 5 a from t\nfetch next from c", "select * from t\nselect a from u order by a offset 0 rows fetch next 5 rows only", "select top 5 a from t delete u output deleted.*",
            "select [top], 5 from t", "select * from t limit 5", "exec p", "fetch next from c", "select max(top5) from t", "",
        ] { #expect(cap(sql) == byDefault, "\(sql)") }
        #expect(byDefault.stopped == "stopped at the default of 1,000; use TOP to see up to 100,000")
    }

    @Test func anErrorSaysWhereItIs() {
        let error = DatabaseError(kind: .query, message: "syntax error", hint: "check it", position: 10)
        #expect(QueryText.describe(error, in: "select\n  from") == "syntax error\nHint: check it\nAt line 2, column 3.")
        #expect(QueryText.describe(DatabaseError(kind: .canceled, message: "whatever"), in: "") == "Canceled.")
        var undone = DatabaseError(kind: .canceled, message: "whatever")
        undone.rolledBackBefore = true
        #expect(
            QueryText.describe(undone, in: "")
                == "Canceled.\nThe statements before it in the same transaction were rolled back.")
    }

    @Test func cellsAreOneLineAndCopiesAreWhole() {
        #expect(QueryText.cell("a\nb\r\nc\td") == "a↵b↵c    d")
        #expect(QueryText.cell(String(repeating: "x", count: 600)).count == 501)
        #expect(QueryText.tabSeparated([["a", nil], ["b\nc", "d"]]) == "a\t\nb\nc\td")
    }

    @Test func aWaitIsCountedInWholeSeconds() {
        #expect(QueryText.waited(.milliseconds(1_900)) == "1 s")
        #expect(QueryText.waited(.seconds(59)) == "59 s")
        #expect(QueryText.waited(.seconds(65)) == "1 min 5 s")
        #expect(QueryText.waited(.seconds(3_600)) == "60 min 0 s")
    }
}

@MainActor
@Suite struct QueryPaneTests {
    private let app = AppDelegate()

    @Test func itSavesItsConnectionWithoutThePasswordAndItsText() {
        let pane = QueryPane(
            settings: ["url": "postgresql://me:secret@db/app", "text": "select 1"], appearance: Appearance())
        #expect(pane.savedKind == "query")
        #expect(pane.savedSettings == ["driver": "postgres", "url": "postgresql://me@db/app", "text": "select 1"])
        #expect(pane.currentDirectory == nil)
        #expect(!pane.isBusy)
    }

    /// The connection line's URL picks the driver, and that driver takes
    /// the password out of it before it is saved.
    @Test func aMySQLURLMakesAMySQLTab() {
        let pane = QueryPane(
            settings: ["url": "mysql://me:secret@db/app", "text": "select 1"], appearance: Appearance())
        #expect(pane.savedSettings == ["driver": "mysql", "url": "mysql://me@db/app", "text": "select 1"])
        // Blank, a MySQL tab stays one: the local socket and ~/.my.cnf.
        let blank = QueryPane(settings: ["driver": "mysql", "url": "", "text": ""], appearance: Appearance())
        #expect(blank.savedSettings == ["driver": "mysql", "text": ""])
    }

    /// Saved by a build that had a driver this one lacks: kept, not dropped.
    @Test func aTabForAnUnknownDriverKeepsWhatItHad() {
        let pane = QueryPane(settings: ["driver": "oracle", "url": "x", "text": "t"], appearance: Appearance())
        #expect(pane.savedSettings == ["driver": "oracle", "url": "x", "text": "t"])
    }

    @Test func aQueryTabIsSavedAndComesBack() throws {
        let source = TerminalWindowController(app: app)
        source.newTab(directory: nil)
        source.newQueryTab()
        #expect(source.activePane is QueryPane)
        #expect(source.activePane?.keyView.window === source.window)

        let saved = try #require(source.snapshot())
        let query = try #require(saved.panes.first { $0.kind == "query" })
        #expect(query.settings == ["driver": "postgres", "text": ""])
        let reread = try JSONDecoder().decode(SavedState.Window.self, from: JSONEncoder().encode(saved))

        let copy = TerminalWindowController(app: app)
        #expect(copy.restore(reread))
        #expect(copy.pane(query.id) is QueryPane)
        #expect(copy.layout.panes.filter { copy.pane($0) is TerminalPane }.count == 1)
        source.window?.close()
        copy.window?.close()
    }
}

@Suite struct QueryTextIdentifierTests {
    @Test func quotesOnlyWhatNeedsIt() {
        let dialect = SQLDialect(keywords: ["select", "user"])
        #expect(QueryText.identifier("orders", in: dialect) == "orders")
        #expect(QueryText.identifier("order_items2", in: dialect) == "order_items2")
        #expect(QueryText.identifier("user", in: dialect) == "\"user\"")
        #expect(QueryText.identifier("Orders", in: dialect) == "\"Orders\"")
        #expect(QueryText.identifier("2fa", in: dialect) == "\"2fa\"")
        #expect(QueryText.identifier("a\"b", in: dialect) == "\"a\"\"b\"")
        let backticks = SQLDialect(keywords: [], identifierQuotes: [.init("`", "`")])
        #expect(QueryText.identifier("My Table", in: backticks) == "`My Table`")
    }

    @Test func aPreviewNamesTheTableInItsSchema() {
        let dialect = SQLDialect(keywords: [])
        #expect(QueryText.preview(schema: "public", table: "Users", in: dialect)
            == "select * from public.\"Users\";")
    }
}
