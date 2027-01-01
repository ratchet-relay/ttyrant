import Foundation
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

/// What needs no server, so that CI runs it everywhere.
@Suite struct SQLServerModuleTextTests {
    private let driver = SQLServerDriver()

    @Test func aStoredDefinitionReplacesItself() {
        func replacing(_ text: String) -> String? { SQLServerModule.replacing(text) }
        // As the server keeps `create or alter view`.
        #expect(replacing("create     view v as select 1") == "create or alter view v as select 1")
        #expect(replacing("-- create it\nCREATE\nVIEW v as select 1") == "-- create it\nCREATE OR ALTER\nVIEW v as select 1")
        #expect(replacing("select 1") == nil)
        for text in ["create or alter proc p as select 1", "/* a */ CREATE /* b */ OR ALTER proc p as select 1"] { #expect(replacing(text) == text) }
        // Not one in the body.
        #expect(replacing("alter proc p as create table #t (a int)") == nil)
    }

    @Test func aViewComesApart() throws {
        let plain = try #require(SQLServerModule.view("create view [as].v (a, [as]) with schemabinding /* as */ as\nselect 1 as a, 2 as b;\n"))
        #expect(plain.head == "create view [as].v (a, [as]) with schemabinding /* as */ as")
        #expect(plain.query == "select 1 as a, 2 as b" && plain.tail.isEmpty)
        let checked = try #require(SQLServerModule.view("create view v as select a from t -- with check option\nWITH CHECK  OPTION;"))
        #expect(checked.query == "select a from t -- with check option\nWITH CHECK  OPTION" && checked.tail.isEmpty)
        let ended = try #require(SQLServerModule.view("create view v as select ';' x; -- why; not\n;"))
        #expect(ended.query == "select ';' x -- why; not" && ended.tail.isEmpty)
        // In less than minutes.
        let comment = "/* " + String(repeating: "and so on ", count: 20_000) + "*/"
        #expect(try #require(SQLServerModule.view("create view v as select 1 a " + comment + " , 2 b;")).query.hasSuffix(", 2 b"))
        #expect(SQLServerModule.view("create procedure p as select 1") == nil)
    }

    @Test func aRoutineIsMadeWithoutATransactionAroundIt() {
        #expect(driver.script(creatingRoutine: "create proc p as select 1;\n").sql == "create proc p as select 1;\n")
        let object = CatalogObject(kind: .procedure, schema: "dbo", name: "p")
        let script = driver.script(changing: object, to: "create or alter proc p as select 1")
        #expect(script.isAtomic && script.sql == "create or alter proc p as select 1;\n")
        #expect(driver.dialect.routineCreated(by: "create or alter proc [a b].p as select 1") == CatalogObject(kind: .procedure, schema: "a b", name: "p"))
    }

    @Test func aCallShowsWhatComesBack() {
        func call(_ kind: String, _ parameters: [RoutineParameter], detail: String? = nil) -> String? {
            driver.call(CatalogNode(name: "p", kind: kind, detail: detail, parameters: parameters), named: "dbo.p")
        }
        #expect(call("procedure", []) == "EXEC dbo.p;\n")
        #expect(
            call("procedure", [
                .init(name: "@id", type: "int"), .init(name: "@rows", type: "[dbo].[Ids] READONLY"), .init(name: "@total", type: "decimal(9,2)", mode: "OUTPUT"),
            ]) == """
                DECLARE @rows [dbo].[Ids];
                DECLARE @total decimal(9,2) = NULL;
                EXEC dbo.p
                    @id = NULL, -- int
                    @rows = @rows, -- [dbo].[Ids] READONLY
                    @total = @total OUTPUT; -- decimal(9,2)
                SELECT @total AS total;

                """)
        #expect(call("function", [.init(name: "@a", type: "int")], detail: "int") == "SELECT dbo.p(\n    NULL -- @a int\n);\n")
        #expect(call("function", [], detail: "table") == "SELECT * FROM dbo.p();\n")
    }
}

/// Against servers, each in a database of its own.
@Suite(.serialized, .enabled(if: !Servers.all.isEmpty, "SQL Server was not tested: TTYRANT_TEST_SQLSERVER names no server"))
struct SQLServerModuleTests {
    private let driver = SQLServerDriver()

    private func withDatabase(_ server: String, _ setup: String, _ body: (any DatabaseConnection) async throws -> Void) async throws {
        let name = "ttyrant_m_\(UUID().uuidString.prefix(8).lowercased())"
        let master = try await driver.connect(Servers.settings(server))
        _ = try await master.run("create database \(name)", rowLimit: 1)
        var failure: (any Error)?
        do {
            var settings = Servers.settings(server)
            settings["database"] = name
            let connection = try await driver.connect(settings)
            do {
                _ = try await connection.run(setup, rowLimit: 1)
                try await body(connection)
            } catch { failure = error }
            await connection.close()
        } catch { failure = error }
        _ = try? await master.run("alter database \(name) set single_user with rollback immediate; drop database \(name)", rowLimit: 1)
        await master.close()
        if let failure { throw failure }
    }

    private func object(_ kind: CatalogObject.Kind, _ name: String, _ schema: String = "sales") -> CatalogObject {
        CatalogObject(kind: kind, schema: schema, name: name)
    }

    private func value(_ connection: any DatabaseConnection, _ sql: String) async throws -> String? {
        try await connection.run(sql, rowLimit: 10).last { !$0.columns.isEmpty }?.rows.first?.first ?? nil
    }

    /// As the editor does it.
    private func save(_ connection: any DatabaseConnection, _ object: CatalogObject, _ change: (String) -> String) async throws {
        let original = try await connection.routine(object)
        let text = change(original.sql)
        try await connection.prepare(changing: object, from: original, to: text)
        _ = try await connection.run(driver.script(changing: object, to: text).sql, rowLimit: 1)
    }

    private static let setup = """
        create schema sales
        GO
        create user reader without login
        create table sales.t (id int not null primary key, n int not null)
        insert sales.t values (1, 10), (2, 20)
        GO
        create view sales.old as select id from sales.t where id > 0 with check option
        GO
        exec sp_rename 'sales.old', 'v'
        grant select on sales.v to reader
        exec sp_addextendedproperty 'MS_Description', N'the view', 'SCHEMA', 'sales', 'VIEW', 'v'
        GO
        create view sales.indexed with schemabinding as select id, n from sales.t
        GO
        create unique clustered index ix on sales.indexed (id)
        create index ix_n on sales.indexed (n) include (id)
        exec sp_addextendedproperty 'MS_Description', N'by n', 'SCHEMA', 'sales', 'VIEW', 'indexed', 'INDEX', 'ix_n'
        GO
        create proc sales.p @id int, @total int output as set @total = @id + 1
        GO
        grant execute on sales.p to reader
        GO
        create function sales.scalar (@a int) returns int as begin return @a * 2 end
        GO
        create function sales.listed (@a int) returns table as return (select @a a)
        GO
        create function sales.filled () returns @t table (a int) as begin insert @t values (1) return end
        GO
        set quoted_identifier off
        GO
        create proc sales.quoted as select "text" a
        GO
        create view sales.quoted_view as select "text" a
        GO
        set quoted_identifier on
        GO
        create proc sales.secret with encryption as select 1
        GO
        create view sales.secret_view with encryption as select 1 a
        """

    @Test(arguments: Servers.all) func routinesAreChangedInPlace(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            #expect(try await connection.routine(object(.procedure, "p")).sql == "create or alter proc sales.p @id int, @total int output as set @total = @id + 1\n")
            try await save(connection, object(.procedure, "p")) { $0.replacingOccurrences(of: "+ 1", with: "+ 5") }
            // Read again it is what was saved, and the statement does not grow.
            #expect(try await connection.routine(object(.procedure, "p")).sql.hasPrefix("create or alter proc sales.p @id int, @total int output as set @total = @id + 5"))
            let nodes = try await connection.catalog().first { $0.name == "sales" }?.children ?? []
            let call = try #require(nodes.first { $0.name == "p" }.flatMap { driver.call($0, named: "sales.p") })
            #expect(try await value(connection, call.replacingOccurrences(of: "@id = NULL", with: "@id = 2")) == "7")
            #expect(try await value(connection, "select count(*) from sys.database_permissions where major_id = object_id('sales.p')") == "1")

            try await save(connection, object(.function, "scalar")) { $0.replacingOccurrences(of: "* 2", with: "* 3") }
            #expect(try await value(connection, "select sales.scalar(2)") == "6")
            try await save(connection, object(.function, "listed")) { $0.replacingOccurrences(of: "select @a a", with: "select @a + 1 a") }
            try await save(connection, object(.function, "filled")) { $0.replacingOccurrences(of: "(1)", with: "(4)") }
            for (name, expected) in [("scalar", "NULL"), ("listed", nil), ("filled", "4")] as [(String, String?)] {
                let sql = try #require(nodes.first { $0.name == name }.flatMap { driver.call($0, named: "sales.\(name)") })
                #expect(try await value(connection, sql) == (expected == "NULL" ? nil : expected))
            }
        }
    }

    @Test(arguments: Servers.all) func aRefusedDefinitionLeavesTheOldOne(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            let old = try await connection.routine(object(.procedure, "p"))
            let text = "-- why\ncreate or alter proc sales.p @id int as\nbegin\n  select 1;\n  selec 2;\nend"
            let script = driver.script(changing: object(.procedure, "p"), to: text)
            do {
                _ = try await connection.run(script.sql, rowLimit: 1)
                Issue.record("It was taken.")
            } catch let error as DatabaseError {
                let place = try #require(error.position.flatMap(script.statement))
                #expect(String(text.unicodeScalars.dropFirst(place.position - 1)).hasPrefix("selec 2"))
            }
            #expect(try await connection.routine(object(.procedure, "p")) == old)
            for wrong in ["create or alter proc p as select 1", "create or alter proc sales.scalar as select 1"] {
                await #expect(throws: DatabaseError.self) { try await connection.prepare(changing: object(.procedure, "p"), from: old, to: wrong) }
            }
        }
    }

    @Test(arguments: Servers.all) func viewsAreChangedInPlace(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            let view = object(.view, "v")
            let definition = try await connection.viewDefinition(of: view)
            // The server keeps the name it had before.
            #expect(definition.head == "create or alter view [sales].[v] as" && definition.tail.isEmpty)
            #expect(definition.query == "select id from sales.t where id > 0 with check option" && definition.closing == nil)
            // Saved twice, nothing is added.
            for _ in 0..<2 {
                let again = try await connection.viewDefinition(of: view)
                #expect(again.query == definition.query)
                _ = try await connection.run(again.statement(with: again.query), rowLimit: 1)
            }
            _ = try await connection.run(definition.statement(with: "select id, n from sales.t where id > 1 -- two"), rowLimit: 1)
            #expect(try await value(connection, "select n from sales.v") == "20")
            #expect(try await connection.viewDefinition(of: view).query == "select id, n from sales.t where id > 1 -- two")
            #expect(try await value(connection, "select count(*) from sys.database_permissions where major_id = object_id('sales.v')") == "1")
            #expect(try await connection.ddl(for: view).contains("N'the view'"))
        }
    }

    @Test(arguments: Servers.all) func aChangedViewKeepsItsIndexes(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            let view = object(.view, "indexed")
            func indexes() async throws -> TableDescription { try await connection.describe(view) }
            let before = try await indexes()
            #expect(before.indexes.count == 2)
            let definition = try await connection.viewDefinition(of: view)
            _ = try await connection.run(definition.statement(with: "select id, n from sales.t where n > 10"), rowLimit: 1)
            #expect(try await indexes().indexes == before.indexes)
            #expect(await !connection.isInTransaction())
            #expect(try await value(connection, "select count(*) from sales.indexed") == "1")
            // Without the column of an index it is refused, and the change with it.
            await #expect(throws: DatabaseError.self) { try await connection.run(definition.statement(with: "select id from sales.t"), rowLimit: 1) }
            _ = try await connection.run("if @@trancount > 0 rollback", rowLimit: 1)
            #expect(try await indexes().indexes == before.indexes)
        }
    }

    @Test(arguments: Servers.all) func aViewKeepsItsDisabledIndexes(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run("alter index ix on sales.indexed disable", rowLimit: 1)
            let definition = try await connection.viewDefinition(of: object(.view, "indexed"))
            _ = try await connection.run(definition.statement(with: definition.query), rowLimit: 1)
            #expect(try await value(connection, "select count(*) from sys.indexes where object_id = object_id('sales.indexed') and is_disabled = 1") == "2")
        }
    }

    @Test(arguments: Servers.all) func statisticsOfAViewAreNotLost(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run("create statistics mine on sales.indexed (n)", rowLimit: 1)
            await #expect { try await connection.viewDefinition(of: object(.view, "indexed")) } throws: {
                ($0 as? DatabaseError)?.message.contains("statistics") == true
            }
        }
    }

    /// Its comments are made again, and nothing else that hangs on it.
    @Test(arguments: Servers.all) func whatElseIsSaidOfAnIndexIsNotLost(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            #expect(try await connection.viewDefinition(of: object(.view, "indexed")).closing?.contains("N'by n'") == true)
            _ = try await connection.run(
                "exec sp_addextendedproperty 'Owner', N'sales team', 'SCHEMA', 'sales', 'VIEW', 'indexed', 'INDEX', 'ix_n'", rowLimit: 1)
            await #expect { try await connection.viewDefinition(of: object(.view, "indexed")) } throws: {
                ($0 as? DatabaseError)?.message.contains("extended properties") == true
            }
        }
    }

    /// As the app does it: on a connection of its own, which is closed after.
    private func rename(_ server: String, _ connection: any DatabaseConnection, _ object: CatalogObject, to name: String) async throws {
        var settings = Servers.settings(server)
        settings["database"] = await connection.currentDatabase()
        let own = try await driver.connect(settings)
        do {
            let sql = try await own.script(renaming: object, to: name) ?? driver.statement(renaming: object, to: name)
            _ = try await own.run(sql, rowLimit: 1)
            #expect(await !own.isInTransaction())
        } catch {
            await own.close()
            throw error
        }
        await own.close()
    }

    /// The text the server keeps has the new name too, and what was granted stays.
    @Test(arguments: Servers.all) func aModuleIsRenamedWithItsText(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for (kind, old) in [
                (.view, "v"), (.view, "quoted_view"), (.procedure, "p"), (.procedure, "quoted"), (.function, "scalar"), (.function, "listed"),
                (.function, "filled"),
            ] as [(CatalogObject.Kind, String)] {
                let new = "new ]'\(old)"
                func facts(_ name: String) async throws -> [String?]? {
                    try await connection.run(
                        """
                        select object_id, uses_quoted_identifier, uses_ansi_nulls,
                          (select count(*) from sys.database_permissions p where p.major_id = m.object_id and p.class = 1),
                          (select count(*) from sys.extended_properties e where e.major_id = m.object_id and e.class = 1)
                        from sys.sql_modules m where object_id = object_id(\(SQLServerDriver.quoted(SQLServerConnection.qualified("sales", name), prefix: "N")))
                        """, rowLimit: 1).first?.rows.first
                }
                let before = try #require(try await facts(old))
                try await rename(server, connection, object(kind, old), to: new)
                #expect(try await facts(new) == before, "\(old)")
                #expect(try await facts(old) == nil, "\(old)")
                let text = try await value(connection, "select definition from sys.sql_modules where object_id = \(before[0] ?? "")")
                #expect(text?.contains("[sales].[new ]]'\(old)]") == true, "\(text ?? "")")
            }
            #expect(try await value(connection, "select sales.[new ]]'scalar](2)") == "4")
        }
    }

    @Test(arguments: Servers.all) func aRenamedViewKeepsItsIndexes(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            let before = try await connection.describe(object(.view, "indexed")).indexes
            try await rename(server, connection, object(.view, "indexed"), to: "by id")
            #expect(before.count == 2)
            var after = try await connection.describe(object(.view, "by id")).indexes
            for index in after.indices {
                after[index].definition = after[index].definition?.replacingOccurrences(of: "[sales].[by id]", with: "[sales].[indexed]")
            }
            #expect(after == before)
        }
    }

    /// There is no text to correct.
    @Test(arguments: Servers.all) func anEncryptedModuleIsRenamed(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for (kind, name) in [(.procedure, "secret"), (.view, "secret_view")] as [(CatalogObject.Kind, String)] {
                #expect(try await connection.script(renaming: object(kind, name), to: "other_\(name)") == nil)
                try await rename(server, connection, object(kind, name), to: "other_\(name)")
            }
            #expect(try await value(connection, "exec sales.other_secret") == "1")
            #expect(try await value(connection, "select a from sales.other_secret_view") == "1")
        }
    }

    /// A taken name, one that others are bound to, and one whose text the server does not take again.
    @Test(arguments: Servers.all) func aRefusedRenameLeavesTheOldOne(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for batch in [
                "create view sales.base with schemabinding as select id from sales.t", "create view sales.bound with schemabinding as select id from sales.base",
                "create table sales.gone (a int)", "create view sales.broken as select a from sales.gone", "drop table sales.gone",
            ] { _ = try await connection.run(batch, rowLimit: 1) }
            for (old, new) in [("v", "t"), ("base", "other"), ("broken", "other")] {
                let text = "select definition from sys.sql_modules where object_id = object_id('sales.\(old)')"
                let before = try #require(try await value(connection, text))
                await #expect(throws: DatabaseError.self, "\(old)") { try await rename(server, connection, object(.view, old), to: new) }
                #expect(try await value(connection, text) == before)
            }
            #expect(try await value(connection, "select object_id('sales.other')") == nil)
        }
    }

    /// `GO` is a name to the server, and the end of a batch to a script.
    @Test(arguments: Servers.all) func aModuleWithALineThatIsOnlyGoIsNotRenamed(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run(
                "declare @made nvarchar(max) = N'create proc sales.cut as select * from sales.t' + nchar(10) + N'GO' + nchar(10) + N'delete from sales.t'; exec (@made)",
                rowLimit: 1)
            await #expect { try await rename(server, connection, object(.procedure, "cut"), to: "other") } throws: {
                ($0 as? DatabaseError)?.message.contains("only GO") == true
            }
            #expect(try await value(connection, "select count(*) from sales.t") == "2")
            #expect(try await value(connection, "select object_id('sales.other')") == nil)
        }
    }

    @Test(arguments: Servers.all) func aChangeMadeDuringARenameIsKept(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for (kind, name, change) in [
                (.procedure, "p", "alter proc sales.p @id int, @total int output as set @total = @id + 2"),
                (.view, "indexed", "create index ix_late on sales.indexed (n desc)"),
            ] as [(CatalogObject.Kind, String, String)] {
                var settings = Servers.settings(server)
                settings["database"] = await connection.currentDatabase()
                let own = try await driver.connect(settings)
                let sql = try #require(try await own.script(renaming: object(kind, name), to: "other"))
                _ = try await connection.run(change, rowLimit: 1)
                await #expect { try await own.run(sql, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.message.contains("was changed while") == true }
                await own.close()
            }
            #expect(try await value(connection, "select definition from sys.sql_modules where object_id = object_id('sales.p')")?.contains("+ 2") == true)
            #expect(try await connection.describe(object(.view, "indexed")).indexes.count == 3)
            #expect(try await value(connection, "select object_id('sales.other')") == nil)
        }
    }

    @Test(arguments: Servers.all) func aModuleThatCallsItselfIsNotRenamed(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for batch in [
                "create proc sales.walk @n int as if @n > 0 begin set @n -= 1; exec sales.walk @n end",
                "create proc sales.short @n int as if @n > 0 exec short 0", "create proc sales.hidden with encryption as exec sales.hidden",
                "create function sales.fact (@n int) returns int as begin return case when @n < 2 then 1 else @n * sales.fact(@n - 1) end end",
                "create proc dbo.p as exec sales.p 1, 2", "create proc sales.lost as select * from sales.nothere; exec sales.lost",
            ] { _ = try await connection.run(batch, rowLimit: 1) }
            for (kind, name) in [(.procedure, "walk"), (.procedure, "short"), (.procedure, "hidden"), (.procedure, "lost"), (.function, "fact")] as [(CatalogObject.Kind, String)] {
                await #expect("\(name)") { try await rename(server, connection, object(kind, name), to: "other") } throws: {
                    ($0 as? DatabaseError)?.message.contains("calls itself") == true
                }
            }
            // One of the same name in another schema is not itself.
            try await rename(server, connection, object(.procedure, "p", "dbo"), to: "other")
        }
    }

    /// One who is not the owner of the database may not read all of its catalog.
    @Test(arguments: Servers.all) func aLoginThatMayChangeAModuleMayRenameIt(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run(
                "create user editor without login; grant alter on schema::sales to editor; grant create view, create procedure to editor", rowLimit: 1)
            _ = try await connection.run("create proc sales.walk as exec sales.walk", rowLimit: 1)
            _ = try await connection.run("execute as user = 'editor'", rowLimit: 1)
            for (kind, name) in [(.procedure, "p"), (.view, "v")] as [(CatalogObject.Kind, String)] {
                let sql = try #require(try await connection.script(renaming: object(kind, name), to: "new_\(name)"))
                _ = try await connection.run(sql, rowLimit: 1)
            }
            await #expect { try await connection.script(renaming: object(.procedure, "walk"), to: "other") } throws: {
                ($0 as? DatabaseError)?.message.contains("calls itself") == true
            }
            _ = try await connection.run("revert", rowLimit: 1)
            #expect(try await value(connection, "select count(*) from sys.objects where name in ('new_p', 'new_v')") == "2")
        }
    }

    /// Everybody who may call it would run its code as whoever renamed it.
    @Test(arguments: Servers.all) func aModuleThatWouldRunAsAnotherUserIsNotRenamed(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for batch in [
                "create user maker without login; grant alter on schema::sales to maker; grant create procedure to maker", "execute as user = 'maker'",
                "create proc sales.theirs with execute as self as select user_name()", "revert",
                "create proc sales.mine with execute as self as select user_name()",
                "create proc sales.named with execute as 'maker' as select user_name()",
            ] { _ = try await connection.run(batch, rowLimit: 1) }
            await #expect { try await rename(server, connection, object(.procedure, "theirs"), to: "other") } throws: {
                ($0 as? DatabaseError)?.message.contains("EXECUTE AS SELF") == true
            }
            #expect(try await value(connection, "exec sales.theirs") == "maker")
            for name in ["mine", "named"] { try await rename(server, connection, object(.procedure, name), to: "new_\(name)") }
            #expect(try await value(connection, "exec sales.new_named") == "maker")
        }
    }

    /// Who may read the view would see a column that was added since.
    @Test(arguments: Servers.all) func aViewThatWouldGetOtherColumnsIsNotRenamed(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for batch in [
                "create view sales.everything as select * from sales.t", "create function sales.every () returns table as return (select * from sales.t)",
                "alter table sales.t add salary int",
            ] { _ = try await connection.run(batch, rowLimit: 1) }
            for (kind, name) in [(.view, "everything"), (.function, "every")] as [(CatalogObject.Kind, String)] {
                let count = "select count(*) from sys.columns where object_id = object_id('sales.\(name)')"
                await #expect("\(name)") { try await rename(server, connection, object(kind, name), to: "other") } throws: {
                    ($0 as? DatabaseError)?.message.contains("columns would change") == true
                }
                #expect(try await value(connection, count) == "2")
                _ = try await connection.run("exec sp_refreshsqlmodule 'sales.\(name)'", rowLimit: 1)
                try await rename(server, connection, object(kind, name), to: "new_\(name)")
            }
        }
    }

    @Test(arguments: Servers.all) func aSignedModuleIsNotRenamed(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run(
                "create certificate signer encryption by password = 'Any-Str0ng-pass' with subject = 'x'\nGO\n"
                    + "add signature to sales.p by certificate signer with password = 'Any-Str0ng-pass'", rowLimit: 1)
            await #expect { try await rename(server, connection, object(.procedure, "p"), to: "q") } throws: {
                ($0 as? DatabaseError)?.message.contains("signed") == true
            }
        }
    }

    @Test(arguments: Servers.all) func aCursorIsCalledAsOne(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run(
                "create proc sales.opened @c cursor varying output, @n int output as begin set @c = cursor for select 1; open @c; set @n = 3 end", rowLimit: 1)
            let node = try #require(try await connection.catalog().first { $0.name == "sales" }?.children.first { $0.name == "opened" })
            #expect(node.parameters?.map(\.type) == ["cursor", "int"])
            #expect(try await value(connection, try #require(driver.call(node, named: "sales.opened"))) == "3")
        }
    }

    @Test(arguments: Servers.all) func aPlainCreateChangesTheOneThereIs(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            try await save(connection, object(.procedure, "p")) { _ in "create procedure sales.p with encryption as select 8 a" }
            let again = driver.script(changing: object(.procedure, "p"), to: "create procedure sales.p with encryption as select 9 a")
            _ = try await connection.run(again.sql, rowLimit: 1)
            #expect(try await value(connection, "exec sales.p") == "9")
        }
    }

    /// It is sent as `CREATE OR ALTER`, which moves all that is behind it.
    @Test(arguments: Servers.all) func anErrorInAPlainCreatePointsIntoItsText(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            // On the line of the added words, and on one after it.
            for text in ["create proc sales.p as selec 2", "-- é🐘\ncreate   proc sales.p as\nbegin\n  select 1;\n  selec 2;\nend"] {
                let script = driver.script(changing: object(.procedure, "p"), to: text)
                let sent = try #require(script.statements.last)
                #expect(sent != text)
                do {
                    _ = try await connection.run(script.sql, rowLimit: 1)
                    Issue.record("It was taken.")
                } catch let error as DatabaseError {
                    let place = try #require(error.position.flatMap(script.statement)).position
                    let moved = try #require(DatabaseError(kind: .query, message: "", position: place).moved(from: sent, to: text).position)
                    #expect(String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(moved - 1))).hasPrefix("selec 2"), "\(text)")
                }
            }
        }
    }

    @Test(arguments: Servers.all) func compressionThatDiffersIsNotLost(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run(
                """
                create partition function pf (int) as range right for values (2)
                create partition scheme ps as partition pf all to ([primary])
                GO
                create view sales.parted with schemabinding as select id, n from sales.t
                GO
                create unique clustered index ix on sales.parted (id) with (data_compression = page on partitions (1)) on ps (id)
                """, rowLimit: 1)
            await #expect(throws: DatabaseError.self) { try await connection.viewDefinition(of: object(.view, "parted")) }
        }
    }

    /// The database's collation says whether it is the same name.
    @Test(arguments: Servers.all) func aNameInAnotherCaseIsTheSameOne(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            try await save(connection, object(.procedure, "p")) { $0.replacingOccurrences(of: "sales.p", with: "SALES.P") }
            #expect(try await connection.routine(object(.procedure, "p")).sql.contains("[sales].[p]"))
        }
    }

    @Test(arguments: Servers.all) func aModuleKeepsTheSettingsItWasMadeWith(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            let view = try await connection.viewDefinition(of: object(.view, "quoted_view"))
            _ = try await connection.run(view.statement(with: "select \"other\" a"), rowLimit: 1)
            _ = try await connection.run("set quoted_identifier on", rowLimit: 1)
            try await save(connection, object(.procedure, "quoted")) { $0.replacingOccurrences(of: "text", with: "other") }
            #expect(try await value(connection, "exec sales.quoted") == "other")
            #expect(try await value(connection, "select a from sales.quoted_view") == "other")
            #expect(try await value(connection, "select count(*) from sys.sql_modules where uses_quoted_identifier = 0 and object_schema_name(object_id) = 'sales'") == "2")
        }
    }

    @Test(arguments: Servers.all) func anEncryptedModuleSaysSo(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            func isRefusal(_ error: any Error) -> Bool { (error as? DatabaseError)?.message.contains("is encrypted") == true }
            await #expect { try await connection.routine(object(.procedure, "secret")) } throws: { isRefusal($0) }
            await #expect { try await connection.viewDefinition(of: object(.view, "secret_view")) } throws: { isRefusal($0) }
        }
    }

    @Test(arguments: Servers.all) func aSignatureIsWarnedAbout(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            _ = try await connection.run(
                """
                create certificate c encryption by password = 'Any-Str0ng-pass' with subject = 'c'
                add signature to sales.p by certificate c with password = 'Any-Str0ng-pass'
                """, rowLimit: 1)
            #expect(try await connection.routine(object(.procedure, "p")).warnings.count == 1)
            try await save(connection, object(.procedure, "p")) { $0 + "\n-- more" }
            #expect(try await connection.routine(object(.procedure, "p")).warnings.isEmpty)
        }
    }

    @Test(arguments: Servers.all) func newOnesAreMadeAndDropped(_ server: String) async throws {
        try await withDatabase(server, Self.setup) { connection in
            for (kind, word) in [(CatalogObject.Kind.view, "VIEW"), (.function, "FUNCTION"), (.procedure, "PROCEDURE")] {
                let name = "[sales].[new \(word)]"
                let template = try #require(driver.template(creating: kind, named: name))
                _ = try await connection.run(driver.script(creatingRoutine: template).sql, rowLimit: 1)
                let made = try await connection.catalog().first { $0.name == "sales" }?.children.first { $0.name == "new \(word)" }
                #expect(made?.kind == kind.rawValue)
                // Not over one there is.
                await #expect(throws: DatabaseError.self) { try await connection.run(template, rowLimit: 1) }
                _ = try await connection.run("DROP \(word) \(name)", rowLimit: 1)
            }
        }
    }
}
