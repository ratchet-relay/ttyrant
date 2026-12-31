import Foundation
import Synchronization
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

/// What of a designed table needs no server.
@Suite struct SQLServerTableChangeScriptTests {
    private let driver = SQLServerDriver()
    private let table = CatalogObject(kind: .table, schema: "dbo", name: "t")

    private func script(_ description: TableDescription, _ edit: (inout TableDraft) -> Void) throws -> TableScript {
        var draft = TableDraft(editing: table, description)
        edit(&draft)
        return try driver.script(for: draft)
    }

    /// So that no batch after one that failed is sent, the COMMIT least of all.
    @Test func everyStatementIsABatch() throws {
        let made = try script(.init(columns: [.init(name: "a", type: "int")])) {
            $0.columns.append(.init(.init(name: "b", type: "int")))
            $0.comment = "it's"
        }
        #expect(made.sql == """
            BEGIN TRANSACTION
            GO
            ALTER TABLE [dbo].[t] ADD [b] int NULL
            GO
            EXEC sys.sp_addextendedproperty N'MS_Description', N'it''s', 'SCHEMA', N'dbo', 'TABLE', N't'
            GO
            COMMIT
            GO

            """)
        #expect(SQLServerBatch.batches(in: made.sql).count == 4)
        // An error's place is found in its statement.
        let position = made.position(5, inStatement: 1)
        let found = try #require(made.statement(at: position))
        #expect(found.index == 1 && found.position == 5)
    }

    @Test func aMaskAndSparseAreSaidAgain() throws {
        let mask = "SPARSE MASKED WITH (FUNCTION = 'default()')"
        let made = try script(.init(columns: [.init(name: "a", type: "varchar(5)", attributes: mask)])) { $0.columns[0].value.type = "varchar(9)" }
        #expect(made.statements == ["ALTER TABLE [dbo].[t] ALTER COLUMN [a] varchar(9) \(mask) NULL"])
    }

    @Test func namesInExpressionsFollowTheirColumns() throws {
        let check = TableDescription.Check(name: "ck", expression: "[a]>(0) AND [dbo].[a]([A])='[a]'")
        let made = try script(.init(columns: [.init(name: "a", type: "int")], checks: [check])) { $0.renameColumn(at: 0, to: "b") }
        #expect(made.statements == [
            "ALTER TABLE [dbo].[t] DROP CONSTRAINT [ck]", "EXEC sp_rename N'[dbo].[t].[a]', N'b', N'COLUMN'",
            "ALTER TABLE [dbo].[t] ADD CONSTRAINT [ck] CHECK ([b]>(0) AND [dbo].[a]([b])='[a]')",
        ])
    }

    @Test func whatWouldBuildTheTableAgainIsRefused() throws {
        func refused(_ column: TableDescription.Column, _ edit: (inout TableDraft) -> Void) {
            #expect(throws: DatabaseError.self) { try script(.init(columns: [column]), edit) }
        }
        let plain = TableDescription.Column(name: "a", type: "int")
        refused(plain) { $0.columns[0].value.generation = .identity(always: false) }
        refused(.init(name: "a", type: "int", isNullable: false, generation: .identity(always: false))) { $0.columns[0].value.generation = nil }
        refused(plain) { $0.columns[0].value.generation = .expression("1", isStored: true) }
        refused(plain) { $0.columns[0].value.generation = .autoIncrement }
        refused(plain) { $0.columns[0].value.onUpdate = "getdate()" }
        refused(plain) { $0.options = [.init(id: "filegroup", label: "Filegroup", value: "other")] }
        refused(plain) { $0.options = [.init(id: "engine", label: "Engine", value: "InnoDB")] }
        refused(plain) { $0.renameColumn(at: 0, to: String(repeating: "x", count: 129)) }
        refused(plain) { $0.indexes = [.init(.init(name: "", parts: [.init(.column("a"))], method: "nonclustered"))] }
        refused(plain) { $0.indexes = [.init(.init(name: "i", parts: [.init(.column("a"), prefixLength: 3)], method: "nonclustered"))] }
        refused(plain) { $0.indexes = [.init(.init(name: "i", parts: [.init(.expression("1"))], method: "nonclustered"))] }
        #expect(throws: DatabaseError.self) { try driver.script(for: TableDraft(creating: CatalogObject(kind: .view, name: "v"))) }
        // Always and by default are the same here.
        let identity = TableDescription.Column(name: "a", type: "int", isNullable: false, generation: .identity(always: false))
        #expect(try script(.init(columns: [identity])) { $0.columns[0].value.generation = .identity(always: true) }.statements.isEmpty)
        // It would have to go for that, so the user says so.
        let computed = TableDescription.Column(name: "c", type: "int", generation: .expression("[a]*(2)", isStored: false))
        #expect(throws: DatabaseError.self) { try script(.init(columns: [plain, computed])) { $0.columns[0].value.type = "bigint" } }
    }

    @Test func aTypeThatKeepsLessIsSaid() throws {
        func warnings(_ old: String, _ new: String) throws -> Int {
            try script(.init(columns: [.init(name: "a", type: old)])) { $0.columns[0].value.type = new }.warnings.count
        }
        for (old, new) in [
            ("decimal(10,4)", "decimal(10,2)"), ("float", "int"), ("float", "real"), ("money", "bigint"), ("int", "bit"), ("datetime2(7)", "date"),
            ("datetime2(7)", "datetime2(3)"), ("datetime", "time(7)"), ("datetimeoffset(7)", "datetime2(7)"), ("datetime", "smalldatetime"),
        ] {
            #expect(try warnings(old, new) == 1, "\(old) to \(new)")
            #expect(try warnings(new, old) == (old == "datetime" && new == "time(7)" ? 1 : 0), "\(new) to \(old)")
        }
        #expect(try warnings("int", "bigint") == 0 && warnings("int", "varchar(20)") == 0)
    }

    @Test func aNameCanFollowItsSchemaAndItsTable() throws {
        let check = TableDescription.Check(name: "ck", expression: "[dbo].[t].[a]>(0) AND [t].[a]<(9)")
        let made = try script(.init(columns: [.init(name: "a", type: "int")], checks: [check])) { $0.renameColumn(at: 0, to: "b") }
        #expect(made.statements.last?.hasSuffix("CHECK ([dbo].[t].[b]>(0) AND [t].[b]<(9))") == true)
    }

    @Test func aTableInMemoryIsRefusedWithItsReason() {
        var description = TableDescription(columns: [.init(name: "a", type: "int")])
        description.fixedReason = "Not this one."
        #expect(throws: DatabaseError(kind: .query, message: "Not this one.")) { try script(description) { $0.comment = "x" } }
    }

    /// A deny that cannot be seen would be lost, and nobody would know.
    @Test func aComputedColumnIsNotMadeAgainBlindly() {
        var description = TableDescription(columns: [.init(name: "c", type: "int", generation: .expression("(1)", isStored: false))])
        description.details = [.init(kind: SQLServerDriver.Details.hidden, part: "t")]
        #expect(throws: DatabaseError.self) { try script(description) { $0.columns[0].value.generation = .expression("(2)", isStored: false) } }
    }

    @Test func maintenanceNamesTheTable() {
        #expect(driver.capabilities.maintenance.map { $0.sql("[it's].t") } == [
            "ALTER INDEX ALL ON [it's].t REBUILD", "ALTER INDEX ALL ON [it's].t REORGANIZE", "UPDATE STATISTICS [it's].t",
            "DBCC CHECKTABLE (N'[it''s].t')",
        ])
    }

    @Test func aMaximumIsALengthToo() {
        let capabilities = driver.capabilities
        var parts = capabilities.parts(of: "nvarchar(max)")
        #expect(parts.isMax && parts.type == "nvarchar(max)")
        parts.length = 50
        #expect(parts.type == "nvarchar(50)")
        #expect(capabilities.parts(capabilities.parts(of: "nvarchar(50)"), renamed: "nvarchar(max)").type == "nvarchar(max)")
        #expect(capabilities.parts(capabilities.parts(of: "nvarchar(max)"), renamed: "varchar").type == "varchar(255)")
    }
}

/// Against servers, in databases of their own.
@Suite(.serialized, .enabled(if: !Servers.all.isEmpty, "SQL Server was not tested: TTYRANT_TEST_SQLSERVER names no server"))
struct SQLServerTableChangeTests {
    private let driver = SQLServerDriver()

    private func withDatabase(_ server: String, collation: String? = nil, _ body: (any DatabaseConnection) async throws -> Void) async throws {
        let name = "ttyrant_d_\(UUID().uuidString.prefix(8).lowercased())"
        let master = try await driver.connect(Servers.settings(server))
        _ = try await master.run("create database [\(name)]" + (collation.map { " collate \($0)" } ?? ""), rowLimit: 1)
        var failure: (any Error)?
        do {
            var settings = Servers.settings(server)
            settings["database"] = name
            let connection = try await driver.connect(settings)
            do { try await body(connection) } catch { failure = error }
            await connection.close()
        } catch { failure = error }
        _ = try? await master.run("alter database [\(name)] set single_user with rollback immediate; drop database [\(name)]", rowLimit: 1)
        await master.close()
        if let failure { throw failure }
    }

    private func table(_ name: String, _ schema: String = "dbo") -> CatalogObject { CatalogObject(kind: .table, schema: schema, name: name) }

    /// Runs what a design comes to, and reads the table back.
    private func apply(_ design: TableDesign, on connection: any DatabaseConnection) async throws -> TableDesign {
        let sql = try driver.script(for: design.draft()).sql
        do { if !sql.isEmpty { _ = try await connection.run(sql, rowLimit: 1) } } catch {
            Issue.record("\(error)\n\(sql)")
            throw error
        }
        let read = TableDesign(editing: design.table, try await connection.describe(design.table))
        #expect(try driver.script(for: read.draft()).statements.isEmpty)
        return read
    }

    private func edit(_ table: CatalogObject, on connection: any DatabaseConnection, _ change: (inout TableDraft) throws -> Void) async throws -> (sql: String, made: TableDescription) {
        var draft = TableDraft(editing: table, try await connection.describe(table))
        try change(&draft)
        let sql = try driver.script(for: draft).sql
        do { _ = try await connection.run(sql, rowLimit: 1) } catch {
            Issue.record("\(error)\n\(sql)")
            throw error
        }
        return (sql, try await connection.describe(table))
    }

    @Test(arguments: Servers.all) func aDesignIsApplied(_ server: String) async throws {
        try await withDatabase(server) { connection in
            var new = TableDesign(creating: table("New One"))
            let id = new.addColumn(.init(name: "id", type: "bigint", generation: .identity(always: false)))
            for name in ["a", "b", "c", "d"] { new.addColumn(.init(name: name, type: "int", comment: "it's \(name)")) }
            new.setInKey(id, true)
            _ = try await apply(new, on: connection)
            _ = try await connection.run(
                """
                alter table [New One] add unique (a), check (c > 0)
                """, rowLimit: 1)
            _ = try await connection.run(
                """
                create index by_c on [New One] (c); create index by_b on [New One] (b) where c > 1;
                alter table [New One] add constraint df_d default 7 for d;
                insert into [New One] (a, b, c, d) values (1, 1, 1, 1)
                """, rowLimit: 1)
            let before = try await connection.describe(table("New One"))
            // The tab compares the two to see whether somebody changed the table.
            #expect(try await connection.describe(table("New One")) == before)
            var design = TableDesign(editing: table("New One"), before)
            #expect(!design.isEdited)
            design[1]?.name = "b"
            design[2]?.name = "a"
            design.drop(3)
            design.drop(4)
            design.addColumn(.init(name: "c", type: "nvarchar(10)", isNullable: false, defaultValue: "N'new'"))
            let made = try #require(try await apply(design, on: connection).original)
            #expect(made.columns.map(\.name) == ["id", "b", "a", "c"] && made.columns[1].comment == "it's a")
            #expect(made.primaryKey?.columns == ["id"] && made.uniqueConstraints.map(\.columns) == [["b"]])
            #expect(made.checks.isEmpty && made.indexes.filter { $0.constraint == nil }.isEmpty)
            #expect(try await connection.run("select * from [New One]", rowLimit: 5).first?.rows == [["1", "1", "1", "new"]])
        }
    }

    @Test(arguments: Servers.all) func foreignKeysAreDesigned(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run(
                """
                create table customers (id int primary key);
                create table Bills (shop int, number int, primary key (shop, number))
                """, rowLimit: 1)
            var new = TableDesign(creating: table("Orders"))
            let id = new.addColumn(.init(name: "id", type: "int"))
            new.setInKey(id, true)
            for name in ["parent", "customer", "shop", "number"] { new.addColumn(.init(name: name, type: "int")) }
            new.addForeignKey(.init(name: "to_self", columns: [1], reference: .itself([id])))
            new.addForeignKey(.init(columns: [2], reference: .table(schema: "dbo", name: "customers", columns: ["id"])))
            var design = try await apply(new, on: connection)
            #expect(design.foreignKeys.count == 2)
            for action in driver.capabilities.foreignKeyActions {
                let key = try #require(design.foreignKeys.first { $0.value.name != "to_self" })
                design[foreignKey: key.id]?.onDelete = action
                design[foreignKey: key.id]?.onUpdate = action
                design = try await apply(design, on: connection)
                let made = try #require(design.foreignKeys.first { $0.value.name == key.value.name })
                #expect(made.value.onDelete == action && made.value.onUpdate == action)
            }
            design[1]?.name = "above"
            design[3]?.name = "store"
            let key = try #require(design.foreignKeys.first { $0.value.name != "to_self" })
            design[foreignKey: key.id] = .init(
                name: "To Bills", columns: [3, 4], reference: .table(schema: "dbo", name: "Bills", columns: ["shop", "number"]), onDelete: "CASCADE")
            design = try await apply(design, on: connection)
            let made = Dictionary(uniqueKeysWithValues: (design.original?.foreignKeys ?? []).map { ($0.name, $0) })
            #expect(made["to_self"]?.columns == ["above"] && made["To Bills"]?.columns == ["store", "number"] && made["To Bills"]?.onDelete == "CASCADE")
            for key in design.foreignKeys { design.dropForeignKey(key.id) }
            #expect(try await apply(design, on: connection).foreignKeys.isEmpty)
        }
    }

    @Test(arguments: Servers.all) func constraintsAreDesigned(_ server: String) async throws {
        try await withDatabase(server) { connection in
            func id(_ name: String, _ design: TableDesign) throws -> Int { try #require(design.constraints.first { $0.value.name == name }).id }
            var new = TableDesign(creating: table("Items"))
            for name in ["code", "Shop", "price", "size"] { new.addColumn(.init(name: name, type: "int")) }
            new.addConstraint(.init(name: "one_code", columns: [1, 0]))
            new.addConstraint(.init(name: "priced", kind: .check, expression: "price > 0"))
            new.addConstraint(.init(kind: .check, expression: "size < 100"))
            var design = try await apply(new, on: connection)
            #expect(design.constraints.count == 3 && !design.constraints.contains { $0.value.name.isEmpty })
            let unnamed = try #require(design.constraints.first { $0.value.kind == .check && $0.value.name != "priced" }).id
            // The renamed column is in an edited check and in an untouched one's table.
            design[0]?.name = "number"
            design[3]?.name = "extent"
            design[constraint: try id("one_code", design)] = .init(name: "One Number", columns: [0, 2])
            design[constraint: try id("priced", design)]?.expression = "price > 5 and 'it''s' <> ''"
            design[constraint: unnamed]?.name = "Small"
            design = try await apply(design, on: connection)
            #expect(design[constraint: try id("One Number", design)]?.columns == [0, 2])
            #expect(design[constraint: try id("Small", design)]?.expression == "[extent]<(100)")
            await #expect(throws: DatabaseError.self) { try await connection.run("insert into Items (price) values (3)", rowLimit: 1) }
            for constraint in design.constraints { design.dropConstraint(constraint.id) }
            #expect(try await apply(design, on: connection).constraints.isEmpty)
        }
    }

    @Test(arguments: Servers.all) func indexesAreDesigned(_ server: String) async throws {
        try await withDatabase(server) { connection in
            func id(_ name: String, _ design: TableDesign) throws -> Int { try #require(design.indexes.first { $0.value.name == name }).id }
            var new = TableDesign(creating: table("Items"))
            let key = new.addColumn(.init(name: "code", type: "int"))
            for name in ["Shop", "price"] { new.addColumn(.init(name: name, type: "int")) }
            new.setInKey(key, true)
            // The key makes room for the clustered one.
            new.addIndex(.init(name: "by_shop", parts: [.init(.column(1)), .init(.column(0), isDescending: true)], method: "clustered"))
            new.addIndex(.init(name: "by_price", parts: [.init(.column(2))], method: "nonclustered"))
            new.addIndex(.init(name: "in_columns", parts: [.init(.column(2)), .init(.column(1))], method: "nonclustered columnstore"))
            var design = try await apply(new, on: connection)
            #expect(design.indexes.map(\.value.method).sorted() == ["clustered", "nonclustered", "nonclustered columnstore"])
            design[1]?.name = "store"
            design[index: try id("by_shop", design)] = .init(name: "One Shop", parts: [.init(.column(1), isDescending: true)], isUnique: true, method: "clustered")
            design[index: try id("by_price", design)]?.name = "Priced"
            let sql = try driver.script(for: design.draft()).sql
            #expect(sql.contains("EXEC sp_rename N'[dbo].[Items].[by_price]', N'Priced', N'INDEX'") && !sql.contains("DROP INDEX [by_price]"))
            design = try await apply(design, on: connection)
            #expect(design[index: try id("One Shop", design)]?.isUnique == true)

            // What the designer does not say is kept.
            _ = try await connection.run(
                """
                create unique index partly on Items (price, code) include (store) where price > 3 with (fillfactor = 60);
                exec sp_addextendedproperty 'MS_Description', 'some', 'SCHEMA', 'dbo', 'TABLE', 'Items', 'INDEX', 'partly';
                alter index partly on Items disable
                """, rowLimit: 1)
            design = TableDesign(editing: design.table, try await connection.describe(design.table))
            design[index: try id("partly", design)]?.parts.reverse()
            design[2]?.name = "cost"
            design = try await apply(design, on: connection)
            let partly = try #require(design.indexes.first { $0.value.name == "partly" }?.original)
            #expect(partly.parts.map(\.term) == [.column("code"), .column("cost")] && partly.includedColumns == ["store"] && partly.predicate == "[cost]>(3)")
            #expect(partly.attributes == "WITH (FILLFACTOR = 60)" && partly.comment == "some" && !partly.isInUse)
            for index in design.indexes { design.dropIndex(index.id) }
            #expect(try await apply(design, on: connection).indexes.isEmpty)
        }
    }

    /// What rests on a column goes before its type changes, and comes back as it was.
    @Test(arguments: Servers.all) func columnsAreChangedUnderWhatRestsOnThem(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run(
                """
                create table things (
                  id int not null identity(5, 5), code varchar(10) not null constraint uq_code unique, size int not null constraint df_size default 3,
                  up int null, name nvarchar(20) null, note varchar(10) masked with (function = 'default()') null, thin int sparse null,
                  half int null, twice as (half * 2) persisted, at datetime2(3) null,
                  constraint pk_things primary key clustered (id desc) with (fillfactor = 90),
                  constraint ck_size check not for replication (size < 100));
                alter table things add constraint fk_up foreign key (up) references things (id);
                alter table things nocheck constraint fk_up;
                create index ix_size on things (size desc) include (name) where size > 1 with (fillfactor = 70);
                create index ix_twice on things (twice);
                exec sp_addextendedproperty 'MS_Description', 'the key', 'SCHEMA', 'dbo', 'TABLE', 'things', 'CONSTRAINT', 'pk_things';
                exec sp_addextendedproperty 'MS_Description', 'doubled', 'SCHEMA', 'dbo', 'TABLE', 'things', 'COLUMN', 'twice';
                insert things (code, size, half, note) values ('a', 4, 2, 'secret')
                """, rowLimit: 1)
            let before = try await connection.describe(table("things"))
            let (sql, made) = try await edit(table("things"), on: connection) { draft in
                func change(_ name: String, _ edit: (inout TableDescription.Column) -> Void) {
                    for place in draft.columns.indices where draft.columns[place].original?.name == name { edit(&draft.columns[place].value) }
                }
                change("id") { $0.type = "bigint" }
                change("up") { $0.type = "bigint" }
                change("code") { $0.type = "varchar(30)" }
                change("size") { $0.type = "bigint"; $0.comment = "how big" }
                change("name") { $0.collation = "Latin1_General_BIN2"; $0.type = "nvarchar(40)" }
                change("note") { $0.type = "varchar(20)" }
                change("thin") { $0.type = "bigint" }
                change("twice") { $0.generation = .expression("[half]*(3)", isStored: true) }
                draft.columns.removeAll { $0.value.name == "at" }
            }
            func column(_ name: String) throws -> TableDescription.Column { try #require(made.columns.first { $0.name == name }) }
            #expect(try column("id").type == "bigint" && column("id").generation == .identity(always: false))
            #expect(try column("size").defaultValue == "3" && column("size").defaultName == "df_size" && column("size").comment == "how big")
            #expect(try column("name").collation == "Latin1_General_BIN2")
            #expect(try column("note").attributes?.contains("MASKED") == true && column("thin").attributes == "SPARSE")
            #expect(try column("twice").comment == "doubled")
            #expect(made.primaryKey == before.primaryKey && made.uniqueConstraints == before.uniqueConstraints && made.checks == before.checks)
            #expect(made.foreignKeys == before.foreignKeys && made.foreignKeys.first?.isEnforced == false)
            #expect(made.indexes == before.indexes, "\(sql)")
            #expect(try await connection.run("select id, size, twice from things", rowLimit: 2).first?.rows == [["5", "4", "6"]])
        }
    }

    @Test(arguments: Servers.all) func triggersCommentsAndOptionsAreDesigned(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run("create schema shop", rowLimit: 1)
            var new = TableDesign(creating: table("Items", "shop"))
            new.addColumn(.init(name: "code", type: "int"))
            new.comment = "what's sold"
            let template = driver.template(creatingTrigger: "shop.[Touch It]", on: "shop.Items")
            new.addTrigger(.init(name: "Touch It", definition: template + ";", isEnabled: false, comment: "a trigger"))
            var design = try await apply(new, on: connection)
            #expect(design.comment == "what's sold")
            let made = try #require(design[trigger: 0])
            #expect(made.name == "Touch It" && !made.isEnabled && made.comment == "a trigger" && made.definition == template + ";")

            design[trigger: 0]?.isEnabled = true
            #expect(try driver.script(for: design.draft()).statements == ["ENABLE TRIGGER [shop].[Touch It] ON [shop].[Items]"])
            design = try await apply(design, on: connection)
            design[trigger: 0]?.name = "later"
            design[trigger: 0]?.definition = driver.dialect.triggerStatement(template, named: "later")
            design.comment = ""
            design = try await apply(design, on: connection)
            #expect(design.triggers.map(\.value.name) == ["later"] && design[trigger: 0]?.comment == "a trigger" && design.comment.isEmpty)

            // One made with other settings keeps them.
            _ = try await connection.run(
                "set quoted_identifier off\nGO\ncreate trigger shop.old on shop.Items after delete as print \"gone\"\nGO\nset quoted_identifier on", rowLimit: 1)
            design = TableDesign(editing: design.table, try await connection.describe(design.table))
            let old = try #require(design.triggers.first { $0.value.name == "old" })
            design[trigger: old.id]?.definition = old.value.definition.replacingOccurrences(of: "gone", with: "left")
            design = try await apply(design, on: connection)
            #expect(design.original?.triggers.first { $0.name == "old" }?.settings.count == 1)
            for trigger in design.triggers { design.dropTrigger(trigger.id) }
            #expect(try await apply(design, on: connection).triggers.isEmpty)
            let choices = try await connection.columnChoices()
            #expect(choices.collations.contains { $0.name == "Latin1_General_BIN2" } && choices.tableOptions.isEmpty)
        }
    }

    /// Whatever fails, and `sp_rename` fails without ending its batch, the table is as it was once the connection is closed.
    @Test(arguments: Servers.all) func aScriptThatFailsChangesNothing(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run("create table t (a int null, b int); insert t values (null, 1)", rowLimit: 1)
            let before = try await connection.describe(table("t"))
            let database = await connection.currentDatabase()
            let failing: [(inout TableDraft) -> Void] = [
                { $0.columns.append(.init(.init(name: "wrong", type: "no_such_type"))) },
                { $0.columns[0].value.isNullable = false },
                { $0.triggers = [.init(.init(name: "tr", definition: "CREATE TRIGGER dbo.tr ON dbo.t AFTER INSERT AS selec 1"))] },
                { $0.triggers = [.init(.init(name: "tr", definition: "CREATE TRIGGER dbo.tr ON dbo.t AFTER INSERT AS /* open"))] },
                { $0.columns[1].value.name = "A"; $0.columns[0].value.comment = "x" },
            ]
            for change in failing {
                var settings = Servers.settings(server)
                settings["database"] = database
                let other = try await driver.connect(settings)
                var draft = TableDraft(editing: table("t"), before)
                draft.comment = "changed"
                draft.columns.append(.init(.init(name: "fine", type: "int")))
                change(&draft)
                let sql = try driver.script(for: draft).sql
                await #expect(throws: DatabaseError.self, "\(sql)") { try await other.run(sql, rowLimit: 1) }
                await other.close()
                #expect(try await connection.describe(table("t")) == before, "\(sql)")
            }
        }
    }

    @Test(arguments: Servers.all) func everyTypeOnOfferIsTaken(_ server: String) async throws {
        try await withDatabase(server) { connection in
            let capabilities = driver.capabilities
            let offered = capabilities.columnTypes + (capabilities.otherColumnTypes + capabilities.typeAliases.keys)
                .map { capabilities.parts(ColumnTypeParts(name: ""), renamed: $0).type }
            // A table has one of these.
            let types = offered.enumerated().filter { $1 != "rowversion" || offered.firstIndex(of: $1) == $0 }.map(\.element)
            var draft = TableDraft(creating: table("offered"))
            draft.columns = types.enumerated().map { .init(.init(name: "c\($0)", type: $1)) }
            _ = try await connection.run(try driver.script(for: draft).sql, rowLimit: 1)
            let read = try await connection.describe(table("offered")).columns.map(\.type)
            #expect(read.count == types.count && read.map { capabilities.parts(of: $0).type } == read)
        }
    }

    @Test(arguments: Servers.all) func maintenanceRunsAndSaysWhatIsWrong(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run("create table [it's] (a int primary key)", rowLimit: 1)
            for maintenance in driver.capabilities.maintenance {
                let said = Mutex<[String]>([])
                try await connection.maintain(maintenance.sql("dbo.[it's]")) { message in said.withLock { $0.append(message.text) } }
                #expect(maintenance.name != "Check" || said.withLock { $0.contains { $0.contains("There are 0 rows") } })
                await #expect(throws: DatabaseError.self) { try await connection.maintain(maintenance.sql("dbo.gone")) { _ in } }
            }
        }
    }

    private func rows(_ sql: String, on connection: any DatabaseConnection) async throws -> [[String?]] {
        try await connection.run(sql, rowLimit: 50).last?.rows.map { $0.map { $0 } } ?? []
    }

    private func place(_ name: String, in draft: TableDraft) throws -> Int { try #require(draft.columns.firstIndex { $0.original?.name == name }) }

    /// What the server takes away with a part that is made again, and only says in its catalog.
    @Test(arguments: Servers.all) func whatIsMadeAgainKeepsAllTheServerHasOnIt(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run(
                """
                create user u1 without login; create role r1
                GO
                create default dbo.five as 5
                GO
                create rule dbo.positive as @x > 0
                GO
                create table t (id int not null constraint pk_t primary key, a int not null constraint uq_a unique, b int null constraint df_b default 1,
                  c as (b * 2), f int, r int, g uniqueidentifier rowguidcol not null, n nvarchar(20) null, x xml null);
                deny select on dbo.t (c) to u1; grant select on dbo.t (c) to r1 with grant option;
                exec sp_bindefault 'dbo.five', 't.f'; exec sp_bindrule 'dbo.positive', 't.r';
                create statistics st on t (b, f) where r > 1 with norecompute;
                create index ix_b on t (b); create index ix_off on t (f); alter index ix_off on t disable; alter index uq_a on t disable;
                create primary xml index px on t (x); create xml index sx on t (x) using xml index px for path;
                exec sp_addextendedproperty 'Owner', 'me', 'SCHEMA', 'dbo', 'TABLE', 't', 'INDEX', 'ix_b';
                exec sp_addextendedproperty 'Level', 5, 'SCHEMA', 'dbo', 'TABLE', 't', 'COLUMN', 'c';
                exec sp_addextendedproperty 'Owner', 'you', 'SCHEMA', 'dbo', 'TABLE', 't', 'CONSTRAINT', 'pk_t';
                exec sp_addextendedproperty 'MS_Description', 'one', 'SCHEMA', 'dbo', 'TABLE', 't', 'CONSTRAINT', 'df_b';
                insert t (id, a, b, g, n, r) values (1, 1, 1, newid(), N'日本 é', 3)
                """, rowLimit: 1)
            let before = try await connection.describe(table("t"))
            let (_, made) = try await edit(table("t"), on: connection) { draft in
                for name in ["id", "f", "r"] { draft.columns[try place(name, in: draft)].value.type = "bigint" }
                draft.columns[try place("c", in: draft)].value.generation = .expression("[id]*(3)", isStored: false)
                draft.columns[try place("g", in: draft)].value.isNullable = true
            }
            #expect(made.details == before.details)
            #expect(before.details.filter { $0.kind == "permission" }.count == 2 && before.details.filter { $0.kind == "property" }.count == 4)
            #expect(made.indexes == before.indexes && made.indexes.filter { !$0.isInUse }.map(\.name).sorted() == ["ix_off", "uq_a"])
            #expect(made.columns.first { $0.name == "g" }?.attributes == "ROWGUIDCOL")

            // The index and the statistics rest on it too, once its type changes; a default's comment goes with the default.
            let (_, again) = try await edit(table("t"), on: connection) { draft in
                draft.columns[try place("c", in: draft)].value.generation = .expression("[id]*(4)", isStored: false)
                draft.renameColumn(at: try place("r", in: draft), to: "rr")
                draft.columns[try place("b", in: draft)].value.type = "bigint"
            }
            #expect(again.details.filter { $0.kind != "statistics" && $0.kind != "bound" } == before.details.filter { $0.kind != "statistics" && $0.kind != "bound" })
            #expect(again.details.first { $0.kind == "statistics" }?.values["filter_definition"] == "([rr]>(1))")

            // Text that would be lost is said, and a drop takes the statistics and the bound rule along.
            var draft = TableDraft(editing: table("t"), again)
            draft.columns[try place("n", in: draft)].value.type = "varchar(20)"
            #expect(try driver.script(for: draft).warnings.count == 1)
            draft.columns[try place("n", in: draft)].value.collation = "Latin1_General_100_CI_AS_SC_UTF8"
            #expect(try driver.script(for: draft).warnings.isEmpty)
            let (_, less) = try await edit(table("t"), on: connection) { $0.columns.removeAll { $0.value.name == "rr" } }
            #expect(!less.details.contains { $0.kind == "statistics" || $0.values["what"] == "rule" })
        }
    }

    /// Each a table, a change to it, and what is asked of the server after.
    @Test(arguments: Servers.all) func changesTheServerIsParticularAbout(_ server: String) async throws {
        func column(_ name: String, _ change: @escaping (inout TableDescription.Column) -> Void) -> (inout TableDraft) throws -> Void {
            { draft in change(&draft.columns[try #require(draft.columns.firstIndex { $0.original?.name == name })].value) }
        }
        func rename(_ pairs: [(String, String)]) -> (inout TableDraft) throws -> Void {
            { draft in for (old, new) in pairs { draft.renameColumn(at: try #require(draft.columns.firstIndex { $0.original?.name == old }), to: new) } }
        }
        func drop(_ name: String) -> (inout TableDraft) throws -> Void { { $0.columns.removeAll { $0.original?.name == name } } }
        func index(_ name: String, _ change: @escaping (inout TableDescription.Index) -> Void) -> (inout TableDraft) throws -> Void {
            { draft in change(&draft.indexes[try #require(draft.indexes.firstIndex { $0.original?.name == name })].value) }
        }
        let checks = "select count(*) from sys.check_constraints where parent_object_id = object_id('t')"
        let cases: [(made: String, change: (inout TableDraft) throws -> Void, asked: String, answer: [String?])] = [
            // Types are in brackets too, and a column can be written after its table or before its member.
            ("create table t (date date, created datetime, check (cast(created as date) > '20000101'), check (try_cast(created as date) > '20000101'))",
                drop("date"), checks, ["2"]),
            ("create table t (date date, created datetime, check (cast(created as date) > '20000101'))", rename([("date", "day")]), checks, ["1"]),
            ("create table t (a int, loc geography, check (t.a > 0), check (loc.STSrid = 4326), check (loc.STAsText() <> ''))",
                rename([("a", "b"), ("loc", "place")]), checks + " and (definition like '%place%' or definition like '%[[]b]%')", ["3"]),
            ("create table t (a int, b int, check (t.a > 0))", column("a") { $0.type = "bigint" }, checks, ["1"]),
            // A rename and a drop of what the check rests on.
            ("create table t (a int, b int, constraint ck check (a > 0)); create index ix on t (b) where a > 1",
                { try drop("a")(&$0); $0.checks[0].value.name = "ck2"; try index("ix") { $0.name = "ix2" }(&$0) }, checks, ["0"]),
            // Rows that were never checked.
            ("create table t (a int, b int references t2 (id)); insert t values (-1, 7); alter table t with nocheck add constraint ck check (a > 0)",
                column("a") { $0.type = "bigint" }, "select is_not_trusted from sys.check_constraints", ["1"]),
            ("create table t (id int primary key, a int); insert t values (1, 9); alter table t with nocheck add constraint fk foreign key (a) references t (id)",
                { try column("a") { $0.type = "bigint" }(&$0); try column("id") { $0.type = "bigint" }(&$0) },
                "select is_not_trusted from sys.foreign_keys", ["1"]),
            // An index of the whole table stays when a column goes, and so do keys when one begins to take NULL.
            ("create table t (a int, b int, index cc clustered columnstore)", { try drop("a")(&$0); try column("b") { $0.type = "bigint" }(&$0) },
                "select type_desc from sys.indexes where object_id = object_id('t')", ["CLUSTERED COLUMNSTORE"]),
            ("create table t (a int not null unique); create table o (a int references t (a))", column("a") { $0.isNullable = true },
                "select is_nullable from sys.columns where object_id = object_id('t')", ["1"]),
            ("create table t (a varchar(5) not null, b int); create index ix on t (b) where a > 'b'",
                column("a") { $0.type = "varchar(9)"; $0.isNullable = true }, "select max_length from sys.columns where object_id = object_id('t') and name = 'a'", ["9"]),
            // A foreign key on a unique index of its own table.
            ("create table t (code int not null, parent int); create unique index ux on t (code); alter table t add foreign key (parent) references t (code)",
                index("ux") { $0.parts[0].isDescending = true }, "select count(*) from sys.foreign_keys", ["1"]),
            // Other methods take other columns.
            ("create table t (a int, b int); create index ix on t (a) include (b)", index("ix") { $0.method = "clustered" },
                "select type_desc from sys.indexes where object_id = object_id('t')", ["CLUSTERED"]),
            ("create table t (a int, b int); create index ix on t (a desc) include (b)", index("ix") { $0.method = "nonclustered columnstore" },
                "select count(*) from sys.index_columns where object_id = object_id('t')", ["2"]),
            // The column a table is partitioned by is in where its indexes are kept.
            ("create table t (k int not null, v int, constraint pk primary key (k) on ps (k)); create index ix on t (v) on ps (k)",
                { try rename([("k", "key")])(&$0); try column("v") { $0.type = "bigint" }(&$0); $0.primaryKey?.value.name = "pk2" },
                "select count(distinct data_space_id) from sys.indexes where object_id = object_id('t')", ["1"]),
            // Of a computed column.
            ("create table t (a int, c as (a * 2) persisted); create index ix on t (c); create statistics s on t (c)",
                column("c") { $0.generation = .expression("[a]*(2)", isStored: false) }, "select is_persisted from sys.computed_columns", ["0"]),
            ("create table t (a int, c as (a / 3))", column("c") { $0.type = "decimal(10,2)" },
                "select concat(type_name(user_type_id), scale) from sys.computed_columns", ["decimal2"]),
            // It follows a renamed column, does not keep the limits of the type it was given before, and has no rename of its own.
            ("create table t (a int, c as (a * 2))", { try rename([("a", "b")])(&$0); try column("c") { $0.type = "bigint" }(&$0) },
                "select definition from sys.computed_columns", ["(CONVERT([bigint],[b]*(2)))"]),
            ("create table t (a int, c as (convert(decimal(10,2), a / 3.0)))", column("c") { $0.type = "decimal(10,4)" },
                "select definition from sys.computed_columns", ["(CONVERT([decimal](10,4),[a]/(3.0)))"]),
            ("create table t (a int, c as (a * 2) persisted, d as (a * 3)); create index ix on t (c) where a > 1", rename([("c", "cc"), ("d", "dd")]),
                "select string_agg(name, ' ') within group (order by name) from sys.computed_columns", ["cc dd"]),
            // Only the column a foreign key of the same table points at gets longer.
            ("create table t (code varchar(10) not null, parent varchar(10)); create unique index ux on t (code); alter table t add foreign key (parent) references t (code)",
                { try column("code") { $0.type = "varchar(20)" }(&$0); try column("parent") { $0.type = "varchar(20)" }(&$0) }, "select count(*) from sys.foreign_keys", ["1"]),
            // A default of its own takes the place of a bound one.
            ("create table t (a int, b int); exec sp_bindefault 'five', 't.a'; exec sp_bindefault 'five', 't.b'",
                { try column("a") { $0.defaultValue = "3" }(&$0); try column("b") { $0.defaultValue = "4"; $0.type = "bigint" }(&$0) },
                "select string_agg(definition, ' ') within group (order by parent_column_id) from sys.default_constraints", ["((3)) ((4))"]),
            // A grant that somebody passed on needs the one it came from.
            ("create table t (a int, c as (a * 2)); grant select on dbo.t (c) to r1 with grant option; grant select on dbo.t (c) to bob as r1",
                column("c") { $0.generation = .expression("[a]*(3)", isStored: false) }, "select count(*) from sys.database_permissions where class = 1 and minor_id > 0", ["2"]),
            // Keys of a graph's own columns.
            ("create table t (w int, constraint u unique ($from_id, $to_id), constraint pk primary key ($edge_id)) as edge",
                { $0.columns.append(.init(.init(name: "y", type: "int"))); $0.uniqueConstraints[0].value.name = "u2"; try column("w") { $0.type = "bigint" }(&$0) },
                "select count(*) from sys.key_constraints where parent_object_id = object_id('t')", ["2"]),
            // Names that differ in case only.
            ("create table t (title int, name int)", rename([("name", "old_name"), ("title", "Name")]),
                "select string_agg(name, ' ') within group (order by column_id) from sys.columns where object_id = object_id('t')", ["Name old_name"]),
            ("create table t (name int)", rename([("name", "Name")]), "select name from sys.columns where object_id = object_id('t')", ["Name"]),
            // Of a graph's own columns.
            ("create table t (w int, x int) as edge; create index ix on t ($from_id, w) include ($to_id); create index iy on t ($to_id, $from_id)",
                { $0.columns.append(.init(.init(name: "y", type: "int"))); try column("w") { $0.type = "bigint" }(&$0) },
                "select count(*) from sys.indexes where object_id = object_id('t') and name in ('ix', 'iy')", ["2"]),
        ]
        try await withDatabase(server) { connection in
            _ = try await connection.run(
                """
                create partition function pf (int) as range left for values (10, 20); create partition scheme ps as partition pf all to ([primary])
                GO
                create table t2 (id int primary key); insert t2 values (7); create user r1 without login; create user bob without login
                GO
                create default dbo.five as 5
                """, rowLimit: 1)
            for (made, change, asked, answer) in cases {
                _ = try await connection.run(made, rowLimit: 1)
                do {
                    _ = try await edit(table("t"), on: connection, change)
                    #expect(try await rows(asked, on: connection) == [answer], "\(made)")
                } catch {
                    Issue.record("\(error)\n\(made)")
                    _ = try? await connection.run("if @@trancount > 0 rollback", rowLimit: 1)
                }
                _ = try await connection.run("drop table if exists o; drop table t", rowLimit: 1)
            }
        }
    }

    /// There `a` and `A` are two columns.
    @Test(arguments: Servers.all) func aDatabaseThatMindsCaseKeepsNamesApart(_ server: String) async throws {
        try await withDatabase(server, collation: "Latin1_General_100_CS_AS") { connection in
            _ = try await connection.run("create table t (a int, A int, c int, constraint ck check (A > 0))", rowLimit: 1)
            let (_, made) = try await edit(table("t"), on: connection) { $0.renameColumn(at: 0, to: "b") }
            #expect(made.checks.map(\.expression) == ["[A]>(0)"])
            let (_, less) = try await edit(table("t"), on: connection) { $0.columns.removeFirst() }
            #expect(less.checks.map(\.expression) == ["[A]>(0)"] && less.columns.map(\.name) == ["A", "c"])
        }
    }

    /// By way of the design, which has no rows for a graph's own columns, no parts for an index of the whole table, and no text of
    /// a trigger the server keeps to itself.
    @Test(arguments: Servers.all) func whatTheDesignerCannotShowIsKept(_ server: String) async throws {
        try await withDatabase(server) { connection in
            _ = try await connection.run(
                """
                create table n (w int, constraint pk primary key ($node_id), constraint u unique ($node_id, w)) as node
                GO
                create trigger tr on n with encryption after insert as print 'x'
                GO
                create table facts (a int, b int, index cc clustered columnstore)
                """, rowLimit: 1)
            var design = TableDesign(editing: table("n"), try await connection.describe(table("n")))
            design[0]?.name = "weight"
            design[trigger: 0]?.isEnabled = false
            #expect(design.problem == nil)
            design = try await apply(design, on: connection)
            #expect(design.original?.primaryKey?.columns == ["$node_id"] && design.original?.uniqueConstraints.first?.columns == ["$node_id", "weight"])
            #expect(design.original?.triggers.first?.isEnabled == false)

            design = TableDesign(editing: table("facts"), try await connection.describe(table("facts")))
            design[index: 0]?.name = "all of it"
            #expect(design.problem == nil)
            design[index: 0]?.method = "clustered"
            #expect(design.problem?.contains("needs a column") == true)
        }
    }

    /// Of new tables, and of what is refused before anything is sent.
    @Test(arguments: Servers.all) func newTablesAndRefusals(_ server: String) async throws {
        try await withDatabase(server) { connection in
            var new = TableDraft(creating: table("tree"))
            new.columns = ["code", "parent"].map { .init(.init(name: $0, type: "int", isNullable: $0 == "parent")) }
            new.columns.append(.init(.init(name: "third", type: "decimal(10,2)", generation: .expression("code / 3.0", isStored: false))))
            new.indexes = [.init(.init(name: "ux", parts: [.init(.column("code"))], isUnique: true, method: "nonclustered"))]
            new.foreignKeys = [.init(.init(name: "", columns: ["parent"], referencedTable: "tree", referencedColumns: ["code"]))]
            new.triggers = [.init(.init(name: "tr", definition: """
                CREATE TRIGGER dbo.tr ON dbo.tree AFTER INSERT AS
                MERGE dbo.tree t USING inserted i ON t.code = i.code WHEN MATCHED THEN UPDATE SET parent = i.code;
                """))]
            _ = try await connection.run(try driver.script(for: new).sql, rowLimit: 1)
            let made = try await connection.describe(table("tree"))
            #expect(made.foreignKeys.count == 1 && made.triggers.first?.definition.hasSuffix(";") == true)
            #expect(made.columns.last?.type == "decimal(10,2)")

            // One that is not stored cannot say that it takes no NULL.
            var draft = TableDraft(editing: table("tree"), made)
            draft.columns[2].value.isNullable = false
            #expect(throws: DatabaseError.self) { try driver.script(for: draft) }

            _ = try await connection.run(
                """
                create partition function pf (int) as range left for values (10); create partition scheme ps as partition pf all to ([primary])
                GO
                create table packed (k int, v int); create index ix on packed (v) on ps (k);
                alter index ix on packed rebuild partition = 1 with (data_compression = page)
                """, rowLimit: 1)
            draft = TableDraft(editing: table("packed"), try await connection.describe(table("packed")))
            draft.columns[1].value.type = "bigint"
            #expect(throws: DatabaseError.self) { try driver.script(for: draft) }
        }
    }
}
