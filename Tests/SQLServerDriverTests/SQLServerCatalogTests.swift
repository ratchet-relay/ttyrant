import Foundation
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

/// What of the catalog's reading and writing needs no server, so that CI runs it.
@Suite struct SQLServerScriptTests {
    private let driver = SQLServerDriver()

    @Test func onlyTheServersOwnSchemasAreSystemSchemas() {
        for name in ["sys", "INFORMATION_SCHEMA", "guest", "db_owner", "db_datareader"] { #expect(driver.isSystemSchema(name)) }
        for name in ["dbo", "db_app", "sales"] { #expect(!driver.isSystemSchema(name)) }
    }

    @Test func aRenameIsAProcedures() throws {
        let table = CatalogObject(kind: .table, schema: "a]b", name: "it's")
        #expect(try driver.statement(renaming: table, to: "new [name]") == "EXEC sp_rename N'[a]]b].[it''s]', N'new [name]', N'OBJECT'")
        #expect(try driver.statement(renaming: table, to: String(repeating: "x", count: 128)).contains("xxx"))
        // The procedure would cut it, and say nothing.
        #expect(throws: DatabaseError.self) { try driver.statement(renaming: table, to: String(repeating: "x", count: 129)) }
    }

    @Test func aDatabaseIsMadeWithItsCollation() throws {
        #expect(try driver.statement(creatingDatabase: "My Shop", options: [:]) == "CREATE DATABASE [My Shop]")
        #expect(try driver.statement(creatingDatabase: "shop", options: ["collation": "Latin1_General_CI_AS"]) == "CREATE DATABASE shop COLLATE Latin1_General_CI_AS")
        #expect(throws: DatabaseError.self) { try driver.statement(creatingDatabase: "shop", options: ["collation": "x; drop database y"]) }
        #expect(throws: DatabaseError.self) { try driver.statement(creatingDatabase: "shop", options: ["collation": "x drop database y"]) }
        #expect(driver.statement(droppingDatabase: "My Shop") == "DROP DATABASE [My Shop]")
    }

    @Test func typesAreWrittenAsDeclared() {
        func written(_ name: String, _ schema: String? = nil, length: Int = 0, _ precision: Int = 0, _ scale: Int = 0) -> String {
            SQLServerType(name: name, schema: schema, maxLength: length, precision: precision, scale: scale).written
        }
        #expect(written("nvarchar", length: 100) == "nvarchar(50)")
        #expect(written("nvarchar", length: -1) == "nvarchar(max)")
        #expect(written("varbinary", length: 16) == "varbinary(16)")
        #expect(written("decimal", length: 9, 18, 4) == "decimal(18,4)")
        #expect(written("datetime2", length: 8, 27, 7) == "datetime2(7)")
        #expect(written("int", length: 4, 10) == "int")
        #expect(written("Phone", "dbo", length: 40) == "[dbo].[Phone]")
        #expect(written("timestamp", length: 8) == "rowversion")
        #expect(written("vector", length: 20) == "vector(3)")
    }

    @Test func parenthesesOfTheServersComeOff() {
        for (written, bare) in [
            ("((0))", "0"), ("(getdate())", "getdate()"), ("([a]>(0))", "[a]>(0)"), ("([a]+(1))*([b])", "([a]+(1))*([b])"), ("(')')", "')'"),
            ("('a)(b')", "'a)(b'"), ("()", "()"), ("([a)])", "[a)]"), ("N'x'", "N'x'"),
        ] { #expect(SQLServerTableWriter.bare(written) == bare) }
    }

    /// The server keeps the text it was made with when it is renamed.
    @Test func aRenamedModuleIsMadeUnderItsNameOfNow() {
        func renamed(_ text: String, _ kinds: Set<String> = ["VIEW"]) -> String? { SQLServerScript.renamed(text, to: ("dbo", "v"), kinds: kinds) }
        #expect(renamed("create view dbo.v as select 1") == "create view dbo.v as select 1")
        #expect(renamed("-- a view old\ncreate  view [dbo].[old] as select 1") == "-- a view old\ncreate  view [dbo].[v] as select 1")
        #expect(renamed("create view old as select 1") == "create view [dbo].[v] as select 1")
        #expect(renamed("create proc sales.old @a int as select 1", ["PROC", "PROCEDURE"]) == "create proc [dbo].[v] @a int as select 1")
        #expect(renamed("create view dbo . old as select 1") == "create view [dbo].[v] as select 1")
        #expect(renamed("create view /* a /* b */ view x */ dbo.old -- v\nas select 1") == "create view /* a /* b */ view x */ [dbo].[v] -- v\nas select 1")
        // Not the end of the name.
        #expect(SQLServerScript.renamed("create proc dbo.load@night#1 as select 1", to: ("dbo", "load@night#1"), kinds: ["PROC"]) == "create proc dbo.load@night#1 as select 1")
        #expect(renamed("alter table t add x int") == nil)
        #expect(
            SQLServerScript.renamed(trigger: "create trigger tr on old after insert as print 'on old'", to: ("dbo", "tr2"), on: "t")
                == "create trigger [dbo].[tr2] on [dbo].[t] after insert as print 'on old'")
    }
}

/// Against servers, each in a database of its own.
/// One at a time: each makes databases, which slows a small server down for the tests beside it that measure time.
@Suite(.serialized, .enabled(if: !Servers.all.isEmpty, "SQL Server was not tested: TTYRANT_TEST_SQLSERVER names no server"))
struct SQLServerCatalogTests {
    private func connect(_ server: String, database: String? = nil, user: String? = nil) async throws -> any DatabaseConnection {
        var settings = Servers.settings(server)
        settings["database"] = database
        if let user { (settings["user"], settings["password"]) = (user, Self.password) }
        return try await SQLServerDriver().connect(settings)
    }

    private static let password = "Any-Str0ng-pass"

    /// Runs with as many new databases as asked for, and drops them.
    private func withDatabases(
        _ server: String, _ count: Int = 1, _ body: ([String], any DatabaseConnection) async throws -> Void
    ) async throws {
        let names = (0..<count).map { _ in "ttyrant_c_\(UUID().uuidString.prefix(8).lowercased())" }
        let master = try await connect(server)
        var failure: (any Error)?
        do {
            for name in names { _ = try await master.run(try SQLServerDriver().statement(creatingDatabase: name, options: [:]), rowLimit: 1) }
            try await body(names, master)
        } catch { failure = error }
        for name in names { _ = try? await master.run("alter database [\(name)] set single_user with rollback immediate; drop database [\(name)]", rowLimit: 1) }
        await master.close()
        if let failure { throw failure }
    }

    private func table(_ name: String, _ schema: String = "dbo") -> CatalogObject { CatalogObject(kind: .table, schema: schema, name: name) }

    /// What tables need to be there first.
    private static let ground = """
        create schema sales
        GO
        create default dbo.zero as 0
        GO
        create rule dbo.positive as @x > 0
        GO
        create type sales.Phone from varchar(20) not null
        create partition function by_year (int) as range right for values (2024, 2025)
        create partition scheme years as partition by_year all to ([primary])
        create xml schema collection dbo.shapes as N'<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema"><xsd:element name="a" type="xsd:string"/></xsd:schema>'
        create table sales.customers (id int not null constraint pk_customers primary key, code char(3) not null, region int not null, constraint uq_customers unique (code, region))
        """

    private static let tables: [(name: String, script: String)] = [
        ("orders", """
            create table sales.orders (
              id bigint identity(100, 5) not for replication not null,
              customer int null constraint df_customer default 7,
              code char(3) not null, region int not null,
              [odd ]] name] nvarchar(50) collate Latin1_General_BIN2 null constraint [df odd] default N'it''s',
              amount decimal(18, 4) not null default 0,
              doubled as (amount * 2) persisted not null, shown as (upper([code])),
              phone sales.Phone, at datetime2(3) not null default sysutcdatetime(), offs datetimeoffset null, t time(0),
              data varbinary(max), big nvarchar(max), doc xml(content dbo.shapes), guid uniqueidentifier rowguidcol not null default newid(),
              thin int sparse null, version rowversion not null, card varchar(20) masked with (function = 'partial(0,"XXXX",4)') null, place geography, node hierarchyid,
              ratio float, small real, cash money, flag bit, extra sql_variant,
              constraint pk_orders primary key nonclustered (id desc) with (fillfactor = 80, pad_index = on),
              constraint uq_orders unique clustered (code, region, id),
              constraint ck_amount check (amount >= 0 and amount < 1000000))
            alter table sales.orders with nocheck add constraint ck_old check (region > 0)
            alter table sales.orders add constraint ck_off check not for replication (region < 100)
            alter table sales.orders nocheck constraint ck_off
            alter table sales.orders add constraint fk_customer foreign key (customer) references sales.customers (id) on delete set null on update cascade
            alter table sales.orders with nocheck add constraint fk_code foreign key (code, region) references sales.customers (code, region)
            alter table sales.orders nocheck constraint fk_code
            alter table sales.orders set (lock_escalation = disable)
            create unique index ix_filtered on sales.orders (customer, at desc) include (amount, t) where customer is not null with (ignore_dup_key = off, allow_page_locks = off, fillfactor = 70)
            create index ix_off on sales.orders (flag)
            alter index ix_off on sales.orders disable
            create nonclustered columnstore index ix_columns on sales.orders (amount, region) where region > 5
            exec sp_addextendedproperty 'MS_Description', N'The orders, é🐘', 'SCHEMA', 'sales', 'TABLE', 'orders'
            exec sp_addextendedproperty 'MS_Description', N'It''s odd', 'SCHEMA', 'sales', 'TABLE', 'orders', 'COLUMN', 'odd ] name'
            exec sp_addextendedproperty 'MS_Description', N'the key', 'SCHEMA', 'sales', 'TABLE', 'orders', 'CONSTRAINT', 'pk_orders'
            exec sp_addextendedproperty 'MS_Description', N'the check', 'SCHEMA', 'sales', 'TABLE', 'orders', 'CONSTRAINT', 'ck_amount'
            exec sp_addextendedproperty 'MS_Description', N'the index', 'SCHEMA', 'sales', 'TABLE', 'orders', 'INDEX', 'ix_filtered'
            GO
            create trigger sales.tr_orders on sales.orders after insert, update as begin set nocount on; select 1 end -- the end
            GO
            set quoted_identifier off
            GO
            create trigger sales.tr_off on sales.orders instead of delete as print "none"
            GO
            set quoted_identifier on;
            disable trigger sales.tr_off on sales.orders;
            exec sp_addextendedproperty 'MS_Description', N'the trigger', 'SCHEMA', 'sales', 'TABLE', 'orders', 'TRIGGER', 'tr_orders'
            """),
        ("parted", """
            create table sales.parted (year int not null, id int not null, note varchar(10)) on years(year) with (data_compression = row)
            create clustered index ix_parted on sales.parted (year, id) with (data_compression = page) on years(year)
            create index ix_note on sales.parted (note) on years(year)
            """),
        ("heap", "create table sales.heap (id int, note text) with (data_compression = row)"),
        ("documents", """
            create table sales.documents (id int not null constraint pk_documents primary key, body xml not null)
            create primary xml index ix_body on sales.documents (body)
            create xml index ix_path on sales.documents (body) using xml index ix_body for path
            """),
        ("facts", "create table sales.facts (id int, amount money, index ix_facts clustered columnstore)"),
        ("prices", """
            create table sales.prices (id int not null constraint pk_prices primary key, price money,
              since datetime2 generated always as row start hidden not null, until datetime2 generated always as row end hidden not null, period for system_time (since, until))
            with (system_versioning = on (history_table = sales.prices_before, history_retention_period = 6 months))
            """),
        ("people", """
            create table sales.people (id int, name nvarchar(20)) as node
            create index ix_node on sales.people ($node_id desc, id)
            """),
        ("likes", """
            create table sales.likes (since date) as edge
            create index ix_edge on sales.likes ($from_id, $to_id desc) include (since)
            create unique index ix_id on sales.likes ($edge_id)
            """),
        // An index without a word about its place goes where the table is.
        ("placed", """
            create table sales.placed (year int not null, a int not null, body nvarchar(max), constraint pk_placed primary key nonclustered (a) on [primary]) on years(year)
            create index ix_aligned on sales.placed (a)
            create index ix_default on sales.placed (a) on [primary]
            """),
        ("elsewhere", """
            create table sales.elsewhere (a int not null constraint pk_elsewhere primary key nonclustered, body nvarchar(max)) on elsewhere textimage_on [primary]
            create clustered index ix_clustered on sales.elsewhere (a) on elsewhere
            create index ix_default on sales.elsewhere (a) on [primary]
            create index ix_table on sales.elsewhere (a)
            """),
        ("bound", """
            create table sales.bound (amount int, other int)
            exec sp_bindefault 'dbo.zero', 'sales.bound.amount'
            exec sp_bindrule 'dbo.positive', 'sales.bound.amount'
            """),
    ]

    @Test(arguments: Servers.all) func aTableMadeFromItsDDLDescribesTheSame(_ server: String) async throws {
        try await withDatabases(server, 2) { databases, master in
            let folder = try await master.run("select cast(serverproperty('InstanceDefaultDataPath') as nvarchar(200))", rowLimit: 1).first?.rows.first?[0] ?? ""
            for name in databases {
                _ = try await master.run(
                    "alter database [\(name)] add filegroup elsewhere\nGO\n"
                        + "alter database [\(name)] add file (name = '\(name)_e', size = 8MB, filename = '\(folder)\(name)_e.ndf') to filegroup elsewhere", rowLimit: 1)
            }
            let (first, second) = (try await connect(server, database: databases[0]), try await connect(server, database: databases[1]))
            for connection in [first, second] { _ = try await connection.run(Self.ground, rowLimit: 1) }
            for (name, script) in Self.tables {
                _ = try await first.run(script, rowLimit: 1)
                let (ddl, described) = (try await first.ddl(for: table(name, "sales")), try await first.describe(table(name, "sales")))
                do { _ = try await second.run(ddl, rowLimit: 1) } catch {
                    Issue.record("\(name): \(error)\n\(ddl)")
                    continue
                }
                #expect(try await second.describe(table(name, "sales")) == described, "\(name)")
                #expect(try await second.ddl(for: table(name, "sales")) == ddl)
                #expect(!ddl.contains("-- Not written"), "\(ddl)")
            }
            await first.close()
            await second.close()
        }
    }

    /// Its DDL runs all the same, and says what is not in it.
    @Test(arguments: Servers.all) func whatIsNotWrittenIsNotUsedEither(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.odd (id int not null constraint pk_odd primary key, place geography, body xml)
                create spatial index ix_place on dbo.odd (place)
                create selective xml index ix_paths on dbo.odd (body) for (a = '/a/b')
                exec sp_addextendedproperty 'MS_Description', N'where', 'SCHEMA', 'dbo', 'TABLE', 'odd', 'INDEX', 'ix_place'
                alter index ix_place on dbo.odd disable
                """, rowLimit: 1)
            let ddl = try await connection.ddl(for: table("odd"))
            #expect(ddl.contains("-- Not written: the spatial index ix_place.") && ddl.contains("-- Not written: the xml index ix_paths."), "\(ddl)")
            _ = try await connection.run("drop table dbo.odd\nGO\n" + ddl, rowLimit: 1)
            #expect(try await connection.describe(table("odd")).indexes.map(\.name) == ["pk_odd"])
            await connection.close()
        }
    }

    /// An export of the table leaves them out for that.
    @Test(arguments: Servers.all) func thePeriodOfATableTakesNoValues(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("create schema sales\nGO\n" + (Self.tables.first { $0.name == "prices" }?.script ?? ""), rowLimit: 1)
            #expect(try await connection.columnsRefusingValues(in: "sales.prices") == ["since", "until"])
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func aTableIsDescribed(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run(Self.ground + "\nGO\n" + Self.tables[0].script, rowLimit: 1)
            let orders = try await connection.describe(table("orders", "sales"))
            func column(_ name: String) throws -> TableDescription.Column { try #require(orders.columns.first { $0.name == name }) }
            #expect(orders.columns.count == 26)
            #expect(try column("id") == .init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: false)))
            #expect(try column("odd ] name") == .init(name: "odd ] name", type: "nvarchar(50)", defaultValue: "N'it''s'", collation: "Latin1_General_BIN2", comment: "It's odd", defaultName: "df odd"))
            #expect(try column("doubled").generation == .expression("[amount]*(2)", isStored: true))
            #expect(try column("phone").type == "[sales].[Phone]")
            #expect(try column("amount").defaultValue == "0")
            #expect(orders.primaryKey?.columns == ["id"] && orders.primaryKey?.comment == "the key")
            #expect(orders.uniqueConstraints.map(\.columns) == [["code", "region", "id"]])
            #expect(orders.checks.map(\.name) == ["ck_amount", "ck_off", "ck_old"] && orders.checks.map(\.isEnforced) == [true, false, true])
            let key = try #require(orders.foreignKeys.first { $0.name == "fk_customer" })
            #expect(key.referencedSchema == "sales" && key.referencedTable == "customers" && key.referencedColumns == ["id"])
            #expect(key.onDelete == "SET NULL" && key.onUpdate == "CASCADE")
            let index = try #require(orders.indexes.first { $0.name == "ix_filtered" })
            #expect(index.parts == [.init(.column("customer")), .init(.column("at"), isDescending: true)] && index.includedColumns == ["amount", "t"])
            #expect(index.isUnique && index.method == "nonclustered" && index.predicate == "[customer] IS NOT NULL" && index.isInUse)
            #expect(orders.indexes.first { $0.name == "ix_off" }?.isInUse == false)
            #expect(orders.triggers.map(\.name) == ["tr_off", "tr_orders"] && orders.triggers.map(\.isEnabled) == [false, true])
            #expect(orders.comment == "The orders, é🐘")
            // What cannot be written is said, and what the server put in the table is not taken for the user's.
            _ = try await connection.run("create table dbo.entries (id int not null) with (ledger = on (append_only = on))", rowLimit: 1)
            #expect(try await connection.ddl(for: table("entries")) == """
                CREATE TABLE [dbo].[entries] (
                    [id] int NOT NULL
                );

                -- Not written: that it is a ledger table.

                """)
            await #expect(throws: SQLServerConnection.missing(table("nosuch"))) { try await connection.describe(table("nosuch")) }
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func theCatalogHasEveryKind(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create schema empty
                GO
                create type dbo.Ids as table (id int)
                create table dbo.Orders (id int not null, note nvarchar(20), total decimal(9, 2))
                GO
                create view dbo.open_orders as select id from dbo.Orders
                GO
                create function dbo.cost(@id int, @rate decimal(5, 2) = 1.5) returns decimal(9, 2) as begin return 1 end
                GO
                create function dbo.lines(@id int) returns table as return select @id as id
                GO
                create procedure dbo.ship @ids dbo.Ids readonly, @note varchar(max) output as select 1
                GO
                create procedure dbo.nothing as select 1
                """, rowLimit: 1)
            let catalog = try await connection.catalog()
            let dbo = try #require(catalog.first { $0.name == "dbo" })
            #expect(dbo.children.map(\.name) == ["cost", "lines", "nothing", "open_orders", "Orders", "ship"])
            #expect(dbo.children.map(\.kind) == ["function", "function", "procedure", "view", "table", "procedure"])
            let orders = try #require(dbo.children.first { $0.name == "Orders" })
            #expect(orders.children.map(\.name) == ["id", "note", "total"] && orders.children.map(\.detail) == ["int", "nvarchar(20)", "decimal(9,2)"])
            #expect(dbo.children[0].detail == "decimal(9,2)" && dbo.children[0].signature == "@id int, @rate decimal(5,2)")
            #expect(dbo.children[1].detail == "table" && dbo.children[2].signature == "" && dbo.children[2].parameters == [])
            #expect(dbo.children[5].parameters == [
                .init(name: "@ids", type: "[dbo].[Ids] READONLY"), .init(name: "@note", type: "varchar(max)", mode: "OUTPUT"),
            ])
            #expect(catalog.first { $0.name == "empty" }?.children.isEmpty == true)
            let system = catalog.filter { SQLServerDriver().isSystemSchema($0.name) }
            #expect(system.contains { $0.name == "sys" && $0.children.contains { $0.name == "objects" && !$0.children.isEmpty } })
            #expect(catalog.filter { !SQLServerDriver().isSystemSchema($0.name) }.map(\.name) == ["dbo", "empty"])
            // The session is as it was.
            let settings = try await connection.run("select @@lock_timeout, transaction_isolation_level from sys.dm_exec_sessions where session_id = @@spid", rowLimit: 1)
            #expect(settings.first?.rows == [["-1", "2"]])
            #expect(await connection.reasonToStayOpen() == nil)
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func modulesAreWrittenAsTheyAreNow(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.t (id int not null, a int not null)
                create table dbo.u (id int)
                GO
                create view dbo.old_view with schemabinding as select id, a from dbo.t
                GO
                create unique clustered index ix_view on dbo.old_view (id)
                exec sp_addextendedproperty 'MS_Description', N'the view', 'SCHEMA', 'dbo', 'VIEW', 'old_view'
                exec sp_rename 'dbo.old_view', 'new_view'
                GO
                create proc p @a int = 5 as select @a
                GO
                exec sp_addextendedproperty 'MS_Description', N'the argument', 'SCHEMA', 'dbo', 'PROCEDURE', 'p', 'PARAMETER', '@a'
                GO
                create function dbo.secret() returns int with encryption as begin return 1 end
                GO
                create trigger dbo.tr on dbo.u after insert as select 1
                GO
                exec sp_rename 'dbo.u', 'renamed'
                """, rowLimit: 1)
            func ddl(_ kind: CatalogObject.Kind, _ name: String) async throws -> String { try await connection.ddl(for: .init(kind: kind, schema: "dbo", name: name)) }
            let view = try await ddl(.view, "new_view")
            #expect(view.contains("create view [dbo].[new_view] with schemabinding") && view.contains("GO\n\nEXEC sys.sp_addextendedproperty"))
            #expect(view.contains("CREATE UNIQUE CLUSTERED INDEX [ix_view] ON [dbo].[new_view] ([id])"))
            let procedure = try await ddl(.procedure, "p")
            #expect(procedure.hasPrefix("create proc [dbo].[p] @a int = 5 as select @a\nGO\n"))
            #expect(try await ddl(.table, "renamed").contains("create trigger dbo.tr on [dbo].[renamed] after insert"))
            _ = try await connection.run("drop procedure dbo.p\nGO\n" + procedure, rowLimit: 1)
            #expect(try await ddl(.procedure, "p") == procedure)
            await #expect { try await ddl(.function, "secret") } throws: { ($0 as? DatabaseError)?.message.contains("is encrypted") == true }
            await #expect { try await ddl(.view, "nosuch") } throws: { ($0 as? DatabaseError)?.message == "There is no view dbo.nosuch." }
            #expect(try await connection.ddl(for: .init(kind: .view, schema: "INFORMATION_SCHEMA", name: "TABLES")).lowercased().contains("create view"))
            await connection.close()
        }
    }

    /// It gets what it may see, and no error.
    @Test(arguments: Servers.all) func aLoginWithFewRightsSeesItsPart(_ server: String) async throws {
        let login = "ttyrant_l_\(UUID().uuidString.prefix(8).lowercased())"
        try await withDatabases(server) { databases, master in
            _ = try await master.run("create login [\(login)] with password = '\(Self.password)'", rowLimit: 1)
            let owner = try await connect(server, database: databases[0])
            _ = try await owner.run("""
                create user [\(login)] for login [\(login)]
                create table dbo.hidden (id int not null constraint pk_hidden primary key)
                create type dbo.Phone from varchar(20)
                GO
                create table dbo.seen (id int not null constraint pk_seen primary key default 5, tel dbo.Phone, other int constraint fk_hidden references dbo.hidden (id))
                GO
                create procedure dbo.runs @tel dbo.Phone, @a int as select 1
                GO
                grant select on dbo.seen to [\(login)]
                grant execute on dbo.runs to [\(login)]
                """, rowLimit: 1)
            await owner.close()
            let connection = try await connect(server, database: databases[0], user: login)
            let dbo = try #require(try await connection.catalog().first { $0.name == "dbo" })
            #expect(dbo.children.map(\.name) == ["runs", "seen"])
            // A type it has no right on is there as what it is made from.
            #expect(dbo.children.last?.children.map(\.detail) == ["int", "varchar(20)", "int"])
            #expect(dbo.children.first?.parameters?.map(\.type) == ["varchar(20)", "int"])
            #expect(try await connection.describe(table("seen")).columns.map(\.name) == ["id", "tel", "other"])
            let ddl = try await connection.ddl(for: table("seen"))
            #expect(ddl.contains("-- The column tel has a type this login may not see."))
            #expect(ddl.contains("[id] int NOT NULL") && ddl.contains("-- This login may not see all of this definition."), "\(ddl)")
            await #expect { try await connection.ddl(for: .init(kind: .procedure, schema: "dbo", name: "runs")) } throws: {
                ($0 as? DatabaseError)?.message == "runs has a definition this login may not see."
            }
            await connection.close()
        }
        let master = try await connect(server)
        // The server can take a moment to end the session of a connection that was closed.
        for _ in 0..<20 where (try? await master.run("drop login [\(login)]", rowLimit: 1)) == nil { try await Task.sleep(for: .milliseconds(100)) }
        await master.close()
    }

    /// Else a change that somebody forgot to commit would keep the panel empty.
    @Test(arguments: Servers.all) func aTableBeingChangedDoesNotKeepTheRestFromBeingRead(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let (other, connection) = (try await connect(server, database: databases[0]), try await connect(server, database: databases[0]))
            _ = try await other.run("create table dbo.free (id int); create table dbo.busy (id int)", rowLimit: 1)
            _ = try await other.run("begin transaction; alter table dbo.busy add more int not null default 0", rowLimit: 1)
            #expect(try await connection.catalog().first { $0.name == "dbo" }?.children.map(\.name) == ["busy", "free"])
            // It waits for the other, but not for ever, and can be stopped.
            let reading = Task { try await connection.describe(table("busy")) }
            try await Task.sleep(for: .milliseconds(600))
            reading.cancel()
            await #expect { try await reading.value } throws: { ($0 as? DatabaseError)?.kind == .canceled }
            await #expect { try await connection.describe(table("busy")) } throws: { ($0 as? DatabaseError)?.message.contains("has not committed") == true }
            _ = try await other.run("commit", rowLimit: 1)
            await other.close()
            #expect(try await connection.describe(table("busy")).columns.count == 2)
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func databasesAreMadeRenamedIntoAndDropped(_ server: String) async throws {
        let (driver, name) = (SQLServerDriver(), "ttyrant c \(UUID().uuidString.prefix(8))")
        let master = try await connect(server)
        let collations = try #require(try await master.databaseChoices()["collation"])
        #expect(collations.contains { $0.name == "Latin1_General_100_CS_AS" })
        _ = try await master.run(try driver.statement(creatingDatabase: name, options: ["collation": "Latin1_General_100_CS_AS"]), rowLimit: 1)
        let connection = try await connect(server, database: name)
        // Names differ by their case alone there, also the driver's own.
        _ = try await connection.run("create table dbo.T (id int, name varchar(5)); create table dbo.t (id int)", rowLimit: 1)
        #expect(try await connection.describe(table("T")).columns.count == 2)
        #expect(try await connection.describe(table("t")).columns.count == 1)
        _ = try await connection.run(try driver.statement(renaming: table("T"), to: "it's [new]"), rowLimit: 1)
        #expect(try await connection.catalog().first { $0.name == "dbo" }?.children.map(\.name) == ["it's [new]", "t"])
        #expect(try await connection.ddl(for: table("it's [new]")).hasPrefix("CREATE TABLE [dbo].[it's [new]]] ("))
        await connection.close()
        _ = try await master.run(driver.statement(droppingDatabase: name), rowLimit: 1)
        #expect(try await !master.databases().contains(name))
        await master.close()
    }
}
