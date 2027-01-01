import Foundation
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

/// Changing the rows of a result, against real servers.
@Suite(.serialized, .enabled(if: !Servers.all.isEmpty, "SQL Server was not tested: TTYRANT_TEST_SQLSERVER names no server"))
struct SQLServerRowEditingTests {
    private typealias Connection = any DatabaseConnection

    /// Runs `body` in a database of its own, made by the batches of `setup`. `open` connects to it once more.
    private func withDatabase(
        _ server: String, _ setup: String, _ body: (_ connection: Connection, _ open: () async throws -> Connection) async throws -> Void
    ) async throws {
        let name = "ttyrant_re_" + UUID().uuidString.prefix(8).lowercased()
        let admin = try await SQLServerDriver().connect(Servers.settings(server))
        _ = try await admin.run("create database \(name)", rowLimit: 1)
        var opened: [Connection] = []
        func open() async throws -> Connection {
            var settings = Servers.settings(server)
            settings["database"] = name
            let connection = try await SQLServerDriver().connect(settings)
            opened.append(connection)
            return connection
        }
        let result: Result<Void, any Error>
        do {
            let connection = try await open()
            _ = try await connection.run(setup, rowLimit: 1)
            result = .success(try await body(connection, open))
        } catch { result = .failure(error) }
        for connection in opened { await connection.close() }
        _ = try? await admin.run("alter database \(name) set single_user with rollback immediate; drop database \(name)", rowLimit: 1)
        await admin.close()
        try result.get()
    }

    private func query(_ sql: String, on connection: Connection) async throws -> QueryResult {
        try #require(try await connection.run(sql, rowLimit: 100).last { !$0.columns.isEmpty })
    }

    private func editable(_ sql: String, on connection: Connection) async throws -> (rows: [[String?]], in: EditableRows) {
        let result = try await query(sql, on: connection)
        switch try await connection.editability(of: result) {
        case .editable(let rows): return (result.rows, rows)
        case .readOnly(let reason): throw DatabaseError(kind: .query, message: "\(sql): \(reason)")
        }
    }

    private func reason(_ sql: String, on connection: Connection) async throws -> String? {
        if case .readOnly(let reason) = try await connection.editability(of: try await query(sql, on: connection)) { reason } else { nil }
    }

    private func save(_ changes: [RowChange], _ rows: EditableRows, on connection: Connection) async throws -> SavedRows {
        try await connection.save(try await connection.script(for: changes, in: rows))
    }

    private func failure(_ changes: [RowChange], _ rows: EditableRows, on connection: Connection) async throws -> RowSaveError {
        try #require(await #expect(throws: RowSaveError.self) { _ = try await save(changes, rows, on: connection) })
    }

    @Test(arguments: Servers.all) func saysWhichRowsCanBeEditedAndWhyNot(_ server: String) async throws {
        let setup = """
            create table which (id int primary key, name nvarchar(40), twice as id * 2, stamp rowversion);
            create table bare (a int); create table rounded (x float primary key); create table nullable (a int null unique);
            create table other_key (id int primary key, code varchar(10) not null unique, a int);
            create table replaced (id int primary key); create synonym alias for which; insert which (id) values (1); insert nullable values (1);
            create table past (id int primary key, a int, f datetime2 generated always as row start not null,
              t datetime2 generated always as row end not null, period for system_time (f, t)) with (system_versioning = on (history_table = dbo.old));
            insert past (id, a) values (1, 1)
            GO
            create view seen as select * from which
            GO
            create schema views
            GO
            create view views.which as select * from dbo.which
            GO
            create trigger instead on replaced instead of delete as return
            """
        try await withDatabase(server, setup) { connection, _ in
            let rows = try await editable("select upper(name), name as id, id as k, twice, stamp from which x with (nolock) where id > 0 option (recompile)", on: connection).in
            #expect(rows.table == CatalogObject(kind: .table, schema: "dbo", name: "which"))
            #expect(rows.columns.map { $0?.name } == [nil, "name", "id", "twice", "stamp"])
            #expect(rows.key == [2])
            #expect(rows.columns.map { $0?.readOnlyReason != nil } == [false, false, false, true, true])
            #expect(rows.missingFromNewRows.isEmpty)
            #expect(try await editable("select code, a from other_key", on: connection).in.missingFromNewRows == ["id"])
            #expect(try await editable("select * from [which]", on: connection).in.key == [0])
            let period = try await editable("select id, a from past", on: connection).in
            #expect(period.missingFromNewRows.isEmpty)

            func check(_ sql: String, _ reason: String) async throws {
                let found = try await self.reason(sql, on: connection)
                #expect(found?.contains(reason) == true, "\(sql): \(found ?? "editable")")
            }
            try await check("select x.id, y.name from which x join which y on x.id = y.id", "joins tables")
            try await check("select name from which", "add “id” to the query")
            try await check("select * from bare", "no primary key")
            try await check("select * from nullable", "no primary key")
            try await check("select * from rounded", "rounded")
            try await check("select * from seen", "is a view")
            try await check("select * from views.which", "is a view")
            try await check("select * from alias", "is a synonym")
            try await check("select * from replaced", "INSTEAD OF")
            try await check("select * from old", "history")
            try await check("select * from past for system_time all", "history")
            try await check("select * from sys.objects", "is a view")
            try await check("select * from master.dbo.spt_values", "another database")
            try await check("create table #t (id int primary key); select * from #t", "not a plain SELECT")
            try await check("select * from #t", "temporary table")
            // The rows of the last one, and the server would describe the first.
            try await check("select id from which where id = 1 select id from other_key", "not a plain SELECT")
            try await check("select id + 1 from which", "no column of a table")

            _ = try await connection.run("set textsize 10", rowLimit: 1)
            try await check("select * from which", "TEXTSIZE")
        }
    }

    @Test(arguments: Servers.all) func aRowOfAnotherDatabaseIsNotTakenForOneHere(_ server: String) async throws {
        try await withDatabase(server, "create table here (id int primary key)") { connection, _ in
            let result = try #require(try await connection.run("select * from here\nGO\nuse tempdb", rowLimit: 10).first { !$0.columns.isEmpty })
            guard case .readOnly(let reason) = try await connection.editability(of: result) else {
                Issue.record("editable")
                return
            }
            #expect(reason.contains("has changed"))
        }
    }

    @Test(arguments: Servers.all) func savesUpdatesDeletesAndNewRowsTogether(_ server: String) async throws {
        let setup = "create table every (id int primary key, [Na]]me] nvarchar(40) unique, n int default 7); insert every values (1, 'a', 1), (2, 'b', 2), (3, 'c', 3)"
        try await withDatabase(server, setup) { connection, _ in
            let (rows, table) = try await editable("select * from every order by id", on: connection)
            let script = try await connection.script(
                for: [
                    .insert(values: [.init(0, "9"), .init(1, "it's \\\n 'new'")]),
                    .update(row: rows[0], values: [.init(1, "b"), .init(2, "1")]), .delete(row: rows[1]),
                    .update(row: rows[2], values: [.init(0, "030"), .init(2, nil)]),
                ], in: table)
            #expect(
                script.statements.map(\.sql) == [
                    "DELETE FROM [dbo].[every] WHERE [id] = 2",
                    "UPDATE [dbo].[every] SET [Na]]me] = N'b' WHERE [id] = 1",
                    "UPDATE [dbo].[every] SET [id] = 030, [n] = NULL WHERE [id] = 3",
                    "INSERT INTO [dbo].[every] ([id], [Na]]me]) VALUES (9, N'it''s \\\\\n\n ''new''')",
                ])
            #expect(try await connection.save(script).keys == [["9"], ["1"], nil, ["30"]])
            #expect(
                try await query("select * from every order by id", on: connection).rows
                    == [["1", "b", "1"], ["9", "it's \\\n 'new'", "7"], ["30", "c", nil]])
            #expect(await !connection.isInTransaction())
        }
    }

    /// Its trigger writes rows, numbers them, gives a result and turns counts off.
    @Test(arguments: Servers.all) func newKeysAndCountsAreRightBesideATrigger(_ server: String) async throws {
        let setup = """
            create table log (id int identity (500, 1), a int);
            create table numbered (id int identity primary key, a int, b as a * 2, stamp rowversion);
            create table guided (g uniqueidentifier primary key default newid(), a int);
            create table bound (a int not null, b int not null); insert numbered (a) values (1)
            GO
            create default five as 5
            GO
            exec sp_bindefault 'five', 'bound.b'
            GO
            create trigger on_numbered on numbered after insert, update, delete as
              begin set nocount on; insert log values (1), (2), (3); select 'a trigger' said end
            GO
            create trigger on_guided on guided after insert, update, delete as insert log values (1), (2)
            """
        try await withDatabase(server, setup) { connection, _ in
            _ = try await connection.run("set nocount on", rowLimit: 1)
            let (rows, table) = try await editable("select * from numbered", on: connection)
            #expect(table.columns.map { $0?.readOnlyReason != nil } == [true, false, true, true])
            let keys = try await save([.insert(values: [.init(1, "5")]), .insert(values: []), .update(row: rows[0], values: [.init(1, "6")])], table, on: connection).keys
            #expect(keys == [["2"], ["3"], ["1"]])
            #expect(try await query("select id, a, b from numbered order by id", on: connection).rows == [["1", "6", "12"], ["2", "5", "10"], ["3", nil, nil]])
            // The rowversion tells that it is another row by now.
            #expect(try await failure([.delete(row: rows[0])], table, on: connection).description.contains("has changed"))
            #expect(try await failure([.update(row: rows[0], values: [.init(0, "7")])], table, on: connection).description.contains("numbered by the server"))

            let guided = try await editable("select * from guided", on: connection).in
            let made = try await save([.insert(values: [.init(1, "1")]), .insert(values: [])], guided, on: connection).keys
            let now = try await query("select g from guided order by case when a = 1 then 0 else 1 end", on: connection).rows
            #expect(made == now.map { [$0[0]] })
            let given = "0E984725-C51C-4BF4-9960-E1C80E27ABA0"
            #expect(try await save([.insert(values: [.init(0, given.lowercased())])], guided, on: connection).keys == [[given]])
        }
    }

    @Test(arguments: Servers.all) func oneBadChangeUndoesThemAll(_ server: String) async throws {
        let setup = """
            create table bad (id int primary key, n tinyint check (n < 100), s varchar(3) collate Latin1_General_CI_AS, d date);
            insert bad values (1, 1, 'a', null), (2, 2, 'b', null), (3, 3, 'c', null)
            """
        try await withDatabase(server, setup) { connection, _ in
            // The server would then cut a long text, and take a number that is too large for NULL.
            _ = try await connection.run("set ansi_warnings, arithabort off", rowLimit: 1)
            let (rows, table) = try await editable("select * from bad order by id", on: connection)
            for (column, text, says) in [
                (1, "200", "CHECK"), (1, "500", "tinyint"), (1, "1.5", "whole number"), (2, "long", "truncated"), (2, "Ω", "cannot hold"), (3, "abc", "date"),
                (3, "", "NULL"),
            ] {
                let error = try await failure(
                    [.update(row: rows[0], values: [.init(1, "5")]), .delete(row: rows[1]), .update(row: rows[2], values: [.init(column, text)])],
                    table, on: connection)
                #expect(error.change == 2 && error.description.contains(says), "\(error)")
            }
            #expect(try await query("select * from bad order by id", on: connection).rows == rows)
            #expect(await !connection.isInTransaction())
        }
    }

    @Test(arguments: Servers.all) func aRowThatIsGoneChangedOrThereTwiceIsNotTouched(_ server: String) async throws {
        let setup = """
            create table shared (id int primary key, a nvarchar(9), b nvarchar(9)); insert shared values (1, 'a', 'b'), (2, 'a', 'b'), (3, 'c', 'c')
            """
        try await withDatabase(server, setup) { connection, open in
            let other = try await open()
            let (rows, table) = try await editable("select * from shared order by id", on: connection)
            _ = try await other.run("update shared set b = 'theirs' where id = 1; delete shared where id = 2", rowLimit: 1)
            let good = RowChange.insert(values: [.init(0, "9")])
            let changed = try await failure([good, .update(row: rows[0], values: [.init(1, "mine")])], table, on: connection)
            #expect(changed.change == 1 && changed.description.hasPrefix("The row has changed"))
            #expect(try await failure([good, .delete(row: rows[1])], table, on: connection).description.contains("no longer there"))
            // By a key that is none, and with no more than one row asked for.
            _ = try await other.run("update shared set a = 'c', b = 'c'", rowLimit: 1)
            _ = try await connection.run("set rowcount 1", rowLimit: 1)
            var wrong = table
            wrong.key = [1]
            #expect(try await failure([good, .delete(row: ["1", "c", "c"])], wrong, on: connection).description.contains("finds 2 rows"))
            _ = try await connection.run("set rowcount 0", rowLimit: 1)
            #expect(try await query("select id from shared order by id", on: connection).rows == [["1"], ["3"]])
        }
    }

    @Test(arguments: Servers.all, ["off", "on"]) func theUsersTransactionStaysTheirs(_ server: String, _ aborts: String) async throws {
        let setup = """
            create table mine (id int primary key, a nvarchar(9), d datetime); insert mine values (1, 'a', null)
            create table harsh (id int primary key)
            GO
            create trigger fails on harsh after insert as throw 50000, 'No.', 1
            """
        try await withDatabase(server, setup) { connection, _ in
            let (rows, table) = try await editable("select * from mine", on: connection)
            let harsh = try await editable("select * from harsh", on: connection).in
            _ = try await connection.run("set xact_abort \(aborts); begin transaction; insert mine values (5, 'mine', null)", rowLimit: 1)
            // To look leaves it as it is, also where the server finds an error.
            #expect(try await reason("select * from sys.objects", on: connection) != nil)
            let twice = try await failure([.update(row: rows[0], values: [.init(1, "x")]), .insert(values: [.init(0, "1")])], table, on: connection)
            #expect(twice.change == 1 && !twice.endedTransaction && twice.error.code == "2627")
            let typed = try await failure([.update(row: rows[0], values: [.init(2, "2026-02-31")])], table, on: connection)
            #expect(typed.change == 0 && !typed.endedTransaction)
            _ = try await save([.update(row: rows[0], values: [.init(1, "b")])], table, on: connection)
            #expect(await connection.isInTransaction())
            #expect(try await query("select id, a from mine order by id", on: connection).rows == [["1", "b"], ["5", "mine"]])

            // An error in a trigger ends the whole transaction.
            let lost = try await failure([.insert(values: [.init(0, "1")])], harsh, on: connection)
            #expect(lost.endedTransaction && lost.error.code == "50000")
            #expect(await !connection.isInTransaction())
            #expect(try await query("select id, a from mine order by id", on: connection).rows == [["1", "a"]])
            // And one of ours, which is nothing of the user's.
            #expect(try await failure([.insert(values: [.init(0, "1")])], harsh, on: connection).endedTransaction == false)
            _ = try await save([.update(row: rows[0], values: [.init(1, "c")])], table, on: connection)
            #expect(await !connection.isInTransaction())
        }
    }

    @Test(arguments: Servers.all) func implicitTransactionsAreLeftToTheUser(_ server: String) async throws {
        try await withDatabase(server, "create table soft (id int primary key, a int); insert soft values (1, 1)") { connection, _ in
            let (rows, table) = try await editable("select * from soft", on: connection)
            _ = try await connection.run("set implicit_transactions on", rowLimit: 1)
            _ = try await failure([.insert(values: [.init(0, "1")])], table, on: connection)
            #expect(await !connection.isInTransaction())
            _ = try await save([.update(row: rows[0], values: [.init(1, "2")])], table, on: connection)
            #expect(await connection.isInTransaction())
            _ = try await connection.run("rollback", rowLimit: 1)
            #expect(await !connection.isInTransaction())
            _ = try await connection.run("set implicit_transactions off", rowLimit: 1)
            #expect(try await query("select * from soft", on: connection).rows == rows)
        }
    }

    @Test(arguments: Servers.all) func whatIsTypedIsAValueWhateverItSays(_ server: String) async throws {
        let setup = """
            create type dbo.Word from nvarchar(60)
            GO
            create table typed (id int primary key, bytes varbinary(40), flag bit, num decimal(9, 2), cash money, words dbo.Word, old varchar(60), g uniqueidentifier,
              at datetime, at2 datetime2(3), zoned datetimeoffset(0), doc xml, place hierarchyid, mixed sql_variant);
            insert typed (id, mixed) values (1, 1)
            """
        try await withDatabase(server, setup) { connection, _ in
            _ = try await connection.run("set dateformat dmy; set quoted_identifier off", rowLimit: 1)
            let (rows, table) = try await editable("select * from typed", on: connection)
            let words = "\\'); drop table typed; -- é😀"
            let guid = "0E984725-C51C-4BF4-9960-E1C80E27ABA0"
            let typed: [RowChange.Value] = [
                .init(1, "0x00FF"), .init(2, "true"), .init(3, "+1.5"), .init(4, "12.3456"), .init(5, words), .init(6, "0x41 é'"), .init(7, guid),
                .init(8, "2026-02-01 03:04:05.123"), .init(9, "2026-02-01"), .init(10, "2026-02-01 03:04:05 +02:00"), .init(11, "<a b=\"'\"/>"), .init(12, "/1/"),
            ]
            _ = try await save([.update(row: rows[0], values: typed)], table, on: connection)
            let now = try await query("select * from typed", on: connection).rows[0]
            #expect(
                now == [
                    "1", "0x00FF", "1", "1.50", "12.3456", words, "0x41 é'", guid, "2026-02-01 03:04:05.123", "2026-02-01 00:00:00.000",
                    "2026-02-01 03:04:05 +02:00", "<a b=\"'\"/>", "0x58", "(sql_variant)",
                ])
            for (column, text) in [
                (1, "0x00 or 1=1"), (1, "0xF"), (1, "abc"), (2, "2"), (3, "1--"), (3, "12,50"), (3, "99999999"), (4, "1,5"), (0, "2 or 1=1"), (0, ""), (7, guid + "x"),
                (8, " "), (8, "2026-02-30"), (11, "<a>"), (13, "x"), (5, "a\0b"),
            ] {
                #expect(try await failure([.update(row: now, values: [.init(column, text)])], table, on: connection).change == 0)
            }
            _ = try await save([.insert(values: [.init(0, "2"), .init(1, "0x"), .init(5, ""), .init(6, nil)])], table, on: connection)
            #expect(
                try await query("select datalength(bytes), datalength(words), old from typed where id = 2", on: connection).rows == [["0", "0", nil]])
            // Written as the grid shows it, and found by it.
            _ = try await save([.update(row: now, values: [.init(12, "0x68")]), .delete(row: try #require(try await query("select * from typed where id = 2", on: connection).rows.first))], table, on: connection)
            #expect(try await query("select place.ToString() from typed", on: connection).rows == [["/2/"]])
        }
    }

    @Test(arguments: Servers.all) func rowsAreFoundByKeysOfAnyType(_ server: String) async throws {
        let keys = [
            ("nvarchar(20)", "N'é''\\'"), ("varchar(20)", "'é'"), ("char(4)", "'ab'"), ("datetime", "'20260201 03:04:05.127'"),
            ("datetime2(7)", "'2026-02-01 03:04:05.1234567'"), ("datetimeoffset(3)", "'2026-02-01 03:04:05.123 -05:30'"), ("smalldatetime", "'20260201 03:04'"),
            ("date", "'20260201'"), ("time(7)", "'03:04:05.1234567'"), ("decimal(20,5)", "-12.5"), ("money", "1234.5678"), ("bit", "1"), ("varbinary(8)", "0x00ff"),
            ("binary(4)", "0xff"), ("uniqueidentifier", "newid()"), ("bigint", "-9223372036854775808"), ("hierarchyid", "'/1/2/'"),
        ]
        let setup = keys.enumerated().map { "create table k\($0) (k \($1.0) primary key, a int); insert k\($0) values (\($1.1), 1);" }.joined(separator: "\n")
        try await withDatabase(server, setup) { connection, _ in
            _ = try await connection.run("set dateformat dmy", rowLimit: 1)
            for (place, key) in keys.enumerated() {
                let (rows, table) = try await editable("select * from k\(place)", on: connection)
                do {
                    let saved = try await save([.update(row: rows[0], values: [.init(1, "2")])], table, on: connection)
                    #expect(saved.keys == [[rows[0][0]]], "\(key.0)")
                    #expect(try await query("select * from k\(place)", on: connection).rows == [[rows[0][0], "2"]], "\(key.0)")
                } catch { Issue.record("\(key.0): \(error)") }
            }
        }
    }

    @Test(arguments: Servers.all, ["", "begin transaction", "set xact_abort on; begin transaction"])
    func aStopWhileWaitingForARowSavesNothing(_ server: String, _ start: String) async throws {
        try await withDatabase(server, "create table held (id int primary key, a int); insert held values (1, 1)") { connection, open in
            let other = try await open()
            let (rows, table) = try await editable("select * from held", on: connection)
            let id = try #require(try await query("select @@spid", on: connection).rows[0][0])
            if !start.isEmpty { _ = try await connection.run(start, rowLimit: 1) }
            _ = try await other.run("begin transaction; update held set a = 2", rowLimit: 1)
            let script = try await connection.script(for: [.insert(values: [.init(0, "2")]), .delete(row: rows[0])], in: table)
            let saving = Task { try await connection.save(script) }
            let began = ContinuousClock.now
            while try await query("select count(*) from sys.dm_exec_requests where session_id = \(id) and wait_type like 'LCK%'", on: other).rows != [["1"]],
                ContinuousClock.now - began < .seconds(20) { try await Task.sleep(for: .milliseconds(20)) }
            saving.cancel()
            let error = await #expect(throws: RowSaveError.self) { try await saving.value }
            #expect(error?.error.kind == .canceled && error?.endedTransaction == false)
            #expect(await connection.isInTransaction() == !start.isEmpty)
            _ = try await other.run("rollback", rowLimit: 1)
            #expect(try await query("select * from held", on: connection).rows == rows)
        }
    }

    @Test(arguments: Servers.all) func aDeadlockThatTakesTheUsersTransactionIsTold(_ server: String) async throws {
        try await withDatabase(server, "create table dead (id int primary key, a int); insert dead values (1, 0), (2, 0), (3, 0)") { connection, open in
            let other = try await open()
            let (rows, table) = try await editable("select * from dead order by id", on: connection)
            _ = try await connection.run("set deadlock_priority low; begin transaction; update dead set a = 1 where id = 1", rowLimit: 1)
            _ = try await other.run("begin transaction; update dead set a = 2 where id = 2", rowLimit: 1)
            let waiting = Task { try await other.run("update dead set a = 2 where id = 1", rowLimit: 1) }
            try await Task.sleep(for: .milliseconds(300))
            let error = try await failure([.delete(row: rows[1])], table, on: connection)
            #expect(error.error.code == "1205" && error.endedTransaction)
            #expect(await !connection.isInTransaction())
            _ = try await waiting.value
        }
    }

    @Test(arguments: Servers.all) func aUserWhoMayOnlyDeleteCanDelete(_ server: String) async throws {
        let setup = """
            create table little (id int primary key, a int); insert little values (1, 1), (2, 2); create user low without login;
            grant select, delete on little to low
            """
        try await withDatabase(server, setup) { connection, _ in
            _ = try await connection.run("execute as user = 'low'", rowLimit: 1)
            let (rows, table) = try await editable("select * from dbo.little order by id", on: connection)
            _ = try await save([.delete(row: rows[0])], table, on: connection)
            #expect(try await failure([.update(row: rows[1], values: [.init(1, "9")])], table, on: connection).error.code == "229")
            #expect(try await query("select * from dbo.little", on: connection).rows == [["2", "2"]])
        }
    }

    /// What the login sees of a masked key is another row's.
    @Test(arguments: Servers.all) func aMaskedKeyFindsNoRow(_ server: String) async throws {
        let setup = """
            create table masked (id int masked with (function = 'default()') primary key, name nvarchar(9)); insert masked values (0, 'a'), (1, 'a');
            create table partly (id int primary key, n int masked with (function = 'default()')); insert partly values (1, 5);
            create user low without login; grant select, insert, update, delete on masked to low; grant select, update on partly to low
            """
        try await withDatabase(server, setup) { connection, _ in
            #expect(try await editable("select * from masked", on: connection).in.key == [0])
            _ = try await connection.run("execute as user = 'low'", rowLimit: 1)
            #expect(try await reason("select * from masked", on: connection)?.contains("is masked for this login") == true)
            let (rows, table) = try await editable("select * from partly", on: connection)
            #expect(rows == [["1", "0"]] && table.columns[1]?.type == "int")
            _ = try await save([.update(row: rows[0], values: [.init(1, "7")])], table, on: connection)
            _ = try await connection.run("revert", rowLimit: 1)
            #expect(try await query("select n from partly", on: connection).rows == [["7"]])
        }
    }

    @Test(arguments: Servers.all) func computedColumnsAreKnownWithoutTheirDefinition(_ server: String) async throws {
        let setup = """
            create table made (id int primary key, name nvarchar(9), full_ as isnull(name, N'x'), age as datediff(ms, '20260101', cast(sysdatetime() as date)) + datepart(ms, sysdatetime()));
            insert made (id, name) values (1, 'a'); create user low without login; grant select, insert, update, delete on made to low
            """
        try await withDatabase(server, setup.replacingOccurrences(of: "datediff(ms,", with: "datediff(day,")) { connection, _ in
            for user in ["", "execute as user = 'low'"] {
                if !user.isEmpty { _ = try await connection.run(user, rowLimit: 1) }
                #expect(try await editable("select id, name from dbo.made", on: connection).in.missingFromNewRows.isEmpty)
                let (rows, table) = try await editable("select * from dbo.made", on: connection)
                #expect(table.columns.map { $0?.readOnlyReason?.contains("computed by the table") == true } == [false, false, true, true])
                // `age` is another by now.
                try await Task.sleep(for: .milliseconds(30))
                _ = try await save([.update(row: rows[0], values: [.init(1, "b" + String(user.count))])], table, on: connection)
                #expect(try await failure([.delete(row: rows[0])], table, on: connection).description.contains("has changed"))
            }
        }
    }

    @Test(arguments: Servers.all) func aRowCountOfTheSessionHidesNoColumns(_ server: String) async throws {
        try await withDatabase(server, "create table wide (id int primary key, a int, b int, c int not null); insert wide values (1, 1, 1, 1)") { connection, _ in
            _ = try await connection.run("set rowcount 1", rowLimit: 1)
            let (rows, table) = try await editable("select id, a, b from wide", on: connection)
            #expect(table.missingFromNewRows == ["c"])
            _ = try await save([.update(row: rows[0], values: [.init(2, "2")])], table, on: connection)
        }
    }

    @Test(arguments: Servers.all) func whatTheServerTakesIsTaken(_ server: String) async throws {
        let setup = "create table takes (id int primary key, old varchar(9) collate Latin1_General_CI_AS, at datetime, small smalldatetime, doc xml); insert takes (id, old) values (1, 'caf' + char(233))"
        try await withDatabase(server, setup) { connection, _ in
            _ = try await connection.run("set dateformat dmy", rowLimit: 1)
            let (rows, table) = try await editable("select * from takes", on: connection)
            #expect(rows[0][1] == "café")
            // To Swift the same text, and to the server one it cannot hold.
            #expect(try await failure([.update(row: rows[0], values: [.init(1, "cafe\u{301}")])], table, on: connection).description.contains("cannot hold"))
            var row = rows[0]
            for (typed, held) in [
                ("Feb 1 2026", "2026-02-01 00:00:00"), ("1/2/2026 10:00", "2026-02-01 10:00:00"), ("2026-02-01T03:04:00Z", "2026-02-01 03:04:00"),
                ("2026-02-01 03:05:00Z", "2026-02-01 03:05:00"), ("2026-02-01", "2026-02-01 00:00:00"),
            ] {
                _ = try await save([.update(row: row, values: [.init(2, typed), .init(3, typed)])], table, on: connection)
                row = try await query("select * from takes", on: connection).rows[0]
                #expect(row[2] == held + ".000" && row[3] == held, "\(typed)")
            }
            for start in ["<?xml version=\"1.0\" encoding=\"utf-8\"?>", "<?xml version='1.0' encoding='UTF-8' standalone='yes'?>\n", "<?xml version=\"1.0\"?>"] {
                _ = try await save([.update(row: row, values: [.init(4, start + "<a encoding=\"é\"/>")])], table, on: connection)
                row = try await query("select * from takes", on: connection).rows[0]
                #expect(row[4] == "<a encoding=\"é\"/>")
                _ = try await connection.run("update takes set doc = null", rowLimit: 1)
                row[4] = nil
            }
        }
    }

    @Test(arguments: Servers.all) func vectorsAndJSONTakeTheirValues(_ server: String) async throws {
        try await withDatabase(server, "select 1") { connection, _ in
            let setup = "alter database scoped configuration set preview_features = on\nGO\ncreate table half (id int primary key, v vector(4, float16), whole vector(3), doc json); insert half (id) values (1)"
            // Only SQL Server 2025 has it.
            guard (try? await connection.run(setup, rowLimit: 1)) != nil else { return }
            let (rows, table) = try await editable("select * from half", on: connection)
            _ = try await save([.update(row: rows[0], values: [.init(1, "[1,2,3,4]"), .init(2, "[1,2,3]"), .init(3, "{\"a\":\"é\"}")])], table, on: connection)
            #expect(try await query("select count(*) from half where v is not null and whole is not null and json_value(doc, '$.a') = N'é'", on: connection).rows == [["1"]])
            #expect(try await failure([.update(row: try await query("select * from half", on: connection).rows[0], values: [.init(3, "{a")])], table, on: connection).change == 0)
            #expect(try await failure([.insert(values: [.init(0, "2"), .init(1, "[1,2]")])], table, on: connection).change == 0)
        }
    }

    /// Error 245 would end it, and no savepoint helps.
    @Test(arguments: Servers.all) func readingAgainLeavesTheUsersTransaction(_ server: String) async throws {
        try await withDatabase(server, "create table codes (id int primary key, code varchar(9)); insert codes values (1, '5')") { connection, _ in
            let sql = "select * from codes where code = 5"
            let (rows, table) = try await editable(sql, on: connection)
            #expect(try await connection.runAgain(sql, rowLimit: 10).first?.rows == rows)
            _ = try await connection.run("begin transaction; insert codes values (2, '6')", rowLimit: 1)
            _ = try await save([.update(row: rows[0], values: [.init(1, "abc")])], table, on: connection)
            await #expect(throws: DatabaseError.self) { try await connection.runAgain(sql, rowLimit: 10) }
            #expect(await connection.isInTransaction())
            #expect(try await query("select count(*) from codes", on: connection).rows == [["2"]])
        }
    }

    @Test(arguments: Servers.all) func aSaveOnASilentNetworkCanBeStopped(_ server: String) async throws {
        try await withDatabase(server, "create table silent (id int primary key); insert silent values (1)") { connection, _ in
            let proxy = try SilencingProxy(to: Servers.settings(server))
            defer { proxy.close() }
            var settings = Servers.settings(server)
            (settings["host"], settings["port"], settings["database"]) = ("127.0.0.1", String(proxy.port), await connection.currentDatabase())
            let far = try await SQLServerDriver().connect(settings)
            let (rows, table) = try await editable("select * from silent", on: far)
            let script = try await far.script(for: [.delete(row: rows[0])], in: table)
            proxy.silence()
            let saving = Task { try await far.save(script) }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            saving.cancel()
            // What a stop cannot end would hold the test as well.
            let giveUp = Task { try await Task.sleep(for: .seconds(25)); proxy.hangUp() }
            let error = await #expect(throws: RowSaveError.self) { try await saving.value }
            giveUp.cancel()
            #expect(error?.error.kind == .connection && ContinuousClock.now - start < .seconds(20))
            await far.close()
        }
    }
}
