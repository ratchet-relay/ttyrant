import Foundation
import Synchronization
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

#if canImport(TTYrantUI)
@testable import TTYrantUI

/// Takes the export wizard through its steps to the end; returns the file's text.
@MainActor
private func exported(
    _ table: CatalogObject, structure: Bool, connect: @escaping () async throws -> any DatabaseConnection
) async throws -> String {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let export: TableExport = structure ? .structureAndData : .data
    let model = export.wizard(table, database: "db", connection: "Test", driver: SQLServerDriver(), connect: connect)
    model.folder = folder
    model.format = .sql
    model.rowsPerStatementText = "3"
    while model.step != .progress {
        try #require(model.canGoNext)
        model.next()
    }
    while model.isRunning { try await Task.sleep(for: .milliseconds(5)) }
    switch model.outcome {
    case .finished(let url): return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    case .failed(let message): throw DatabaseError(kind: .query, message: message)
    default: throw DatabaseError(kind: .query, message: "The export did not finish.")
    }
}
#else
/// The wizard is part of the app, which is not built on Linux. This puts the same parts of the driver together.
private func exported(
    _ table: CatalogObject, structure: Bool, connect: @escaping () async throws -> any DatabaseConnection
) async throws -> String {
    let (driver, connection) = (SQLServerDriver(), try await connect())
    let name = SQLServerConnection.qualified(table.schema, table.name)
    let around = try await structure ? connection.ddlAroundRows(of: table) : connection.scriptAroundRows(of: table, into: name)
    let refused = try await connection.columnsRefusingValues(in: name) ?? []
    let columns = try await connection.describe(table).columns.filter {
        if case .expression? = $0.generation { false } else { !refused.contains($0.name) && !around.omitted.contains($0.name) }
    }
    let written = columns.map { driver.writtenValue(of: SQLServerConnection.bracketed($0.name), type: $0.type) }
    let selected = zip(columns, written).map { column, value in
        let name = SQLServerConnection.bracketed(column.name)
        return value.map { "\($0) AS \(name)" } ?? name
    }
    let rows = Mutex<[String]>([]), identities = Mutex<[String]>([])
    try await connection.fetch("SELECT \(selected.joined(separator: ", ")) FROM \(name)\(around.hint)", batchSize: 2, limit: nil) { columns, some in
        identities.withLock { $0 = columns.filter(\.isIdentity).map(\.name) }
        rows.withLock {
            $0 += some.map { row in
                "(" + row.indices.map { written[$0] != nil ? row[$0] ?? "NULL" : driver.literal(row[$0], type: columns[$0].typeName) }.joined(separator: ", ") + ")"
            }
        }
        return true
    }
    let around2 = identities.withLock { $0.isEmpty || around.rowsTable != nil ? nil : driver.givingIdentities(to: name, columns: $0) }
    var text = driver.insertSession(copyingTable: true).opening + around.before + (around2.map { $0.before + "\n" } ?? "")
    let values = rows.withLock { $0 }
    let head = "INSERT INTO \(around.rowsTable ?? name) (\(columns.map { SQLServerConnection.bracketed($0.name) }.joined(separator: ", "))) VALUES\n"
    // The server takes no more in one statement.
    text += stride(from: 0, to: values.count, by: 1000).map { head + values[$0..<min($0 + 1000, values.count)].joined(separator: ",\n") + ";\n" }
        .joined(separator: "GO\n" + around.insertGuard)
    text += (around2.map { $0.after + "\n" } ?? "") + around.after
    if structure { text += try await connection.counters(of: table) }
    await connection.close()
    return text
}
#endif

/// Tables with their rows, in a file and beside themselves.
extension SQLServerCatalogTests {
    /// Every type there is on all servers, with values at the ends of what each takes.
    fileprivate static let everyType = """
        create schema shop
        GO
        create type shop.Phone from varchar(20)
        GO
        create xml schema collection dbo.shapes as N'<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema"><xsd:element name="a" type="xsd:string"/></xsd:schema>'
        GO
        create table shop.[Every ]] type] (
          id int identity(10, 5) not null constraint pk_every primary key, parent int null constraint fk_parent references shop.[Every ]] type] (id),
          t1 tinyint, s2 smallint, b8 bigint, flag bit, dec38 decimal(38, 10), num numeric(5), cash money, coins smallmoney, f float, r real,
          d date, tm time(7), tm0 time(0), dt datetime, sdt smalldatetime, dt2 datetime2(7), dto datetimeoffset(3),
          c char(5), vc varchar(20) collate Latin1_General_BIN2, greek varchar(20) collate Greek_CI_AS, vmax varchar(max), tx text,
          nc nchar(4), nv nvarchar(20), nmax nvarchar(max), ntx ntext, bin binary(4), vb varbinary(20), vbmax varbinary(max), img image,
          guid uniqueidentifier, doc xml, typed xml(dbo.shapes), node hierarchyid, flat geometry, round geography, phone shop.Phone, any_one sql_variant,
          thin int sparse, twice as (t1 * 2) persisted, version rowversion, touched int not null constraint df_touched default 0,
          constraint ck_flag check (flag is not null or t1 is null))
        create unique index ix_filtered on shop.[Every ]] type] (nv) where nv is not null
        create index ix_off on shop.[Every ]] type] (d)
        alter index ix_off on shop.[Every ]] type] disable
        exec sp_addextendedproperty 'MS_Description', N'it''s', 'SCHEMA', 'shop', 'TABLE', 'Every ] type'
        exec sp_addextendedproperty 'MS_Description', N'the key', 'SCHEMA', 'shop', 'TABLE', 'Every ] type', 'CONSTRAINT', 'fk_parent'
        GO
        set identity_insert shop.[Every ]] type] on
        insert shop.[Every ]] type] (id, parent, t1, s2, b8, flag, dec38, num, cash, coins, f, r, d, tm, tm0, dt, sdt, dt2, dto, c, vc, greek, vmax, tx, nc, nv, nmax, ntx,
          bin, vb, vbmax, img, guid, doc, typed, node, flat, round, phone, any_one, thin) values
         (10, 20, 255, -32768, -9223372036854775808, 1, 1234567890123456789012345678.0123456789, -99999, -922337203685477.5808, 214748.3647, 0.1, 0.1,
          '0001-01-01', '23:59:59.9999999', '23:59:59', '1753-01-01', '1900-01-01 00:01', '9999-12-31 23:59:59.9999999', '2026-11-01 01:30:00.123 -05:30',
          'ab', 'it''s $(HOME)', N'αβγ', replicate(cast('x' as varchar(max)), 9000), 'a\\' + char(10) + 'b', N'é', N'🐘 "q"', replicate(cast(N'é' as nvarchar(max)), 5000), N'x\\' + nchar(13) + N'y',
          0x01, 0x, 0x00FF, 0xDEAD, '00000000-0000-0000-0000-0000000000FF', N'<a b="1">é &amp; 🐘</a>', N'<a>x</a>', '/1/2/', geometry::Point(1, 2, 0), geography::Point(1, 2, 4326),
          '555', cast(cast(1.50 as decimal(9, 2)) as sql_variant), 7),
         (15, null, 0, 32767, 9223372036854775807, 0, -0.0000000001, 0, 0.0001, -0.01, -1.7976931348623157e308, 3.4028235e38,
          '9999-12-31', '00:00', '00:00', '9999-12-31 23:59:59.997', '2079-06-06 23:59', '0001-01-01', '0001-01-01 14:00:00 +14:00',
          '', '', '', '', '', '', '', '', '', 0x, null, 0x, 0x, newid(), N'', N'', '/', null, null, '', cast(N'it''s \\' + nchar(10) + N'é🐘' as sql_variant), null),
         (20, 20, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null,
          null, null, null, null, null, null, null, null, null, null, null, null, null)
        insert shop.[Every ]] type] (id, any_one)
          select 100 + 5 * n, v from (values
            (1, cast(cast('ab' as char(5)) as sql_variant)), (2, cast(0x00FF as sql_variant)), (3, cast(cast('2026-01-02T03:04:05.1234567+02:00' as datetimeoffset) as sql_variant)),
            (4, cast(cast('2026-01-02T03:04:05.003' as datetime) as sql_variant)), (5, cast(cast('03:04' as time(0)) as sql_variant)), (6, cast(cast(0.1 as float) as sql_variant)),
            (7, cast(cast(0.1 as real) as sql_variant)), (8, cast(cast(1.2345 as money) as sql_variant)), (9, cast(newid() as sql_variant)), (10, cast(cast('' as varchar(3)) as sql_variant)),
            (11, cast(cast('2026-03-02' as date) as sql_variant)), (12, cast(cast('2026-01-02 03:04' as smalldatetime) as sql_variant)), (13, cast(cast(1 as bit) as sql_variant)),
            (14, cast(cast('x' collate Greek_BIN as varchar(9)) as sql_variant)), (15, cast(cast(5 as tinyint) as sql_variant)), (16, cast(cast('0001-01-01' as datetime2(4)) as sql_variant)),
            (17, cast(cast(-1.25 as smallmoney) as sql_variant)), (18, cast(cast(N'n' as nchar(3)) as sql_variant)), (19, cast(-9223372036854775808 as sql_variant)),
            (-1, cast(N'x''' + nchar(0x301) + nchar(10) + N'GO' + nchar(10) + N'PRINT 1' + nchar(10) + N'GO' + nchar(10) as sql_variant)), (-2, cast(nchar(0xFF07) + N'; ''$(HOME)' + nchar(0xFF07) as sql_variant)),
            (-3, cast(cast(-1.2345678901234567e-7 as float) as sql_variant)), (-4, cast(cast(-3.4028235e38 as real) as sql_variant)), (-5, cast(cast('-0.0' as float) as sql_variant)),
            (-6, cast(cast(replicate('x', 4990) + '''end' as varchar(8000)) as sql_variant)), (-7, cast(cast('ab' as char(8000)) as sql_variant)), (-8, cast(replicate(N'é', 4000) as sql_variant)),
            (20, cast(cast(0x01 as binary(3)) as sql_variant)), (21, cast(cast(1e300 as float) as sql_variant)), (22, cast(cast(12 as decimal(38, 0)) as sql_variant))) t(n, v)
        delete shop.[Every ]] type] where id = 210
        set identity_insert shop.[Every ]] type] off
        GO
        create trigger shop.touching on shop.[Every ]] type] after insert as
          update t set touched = t.touched + 1 from shop.[Every ]] type] t join inserted i on i.id = t.id
        """

    /// Each value as bytes, but for the ones the server makes itself, and what a sql_variant is.
    fileprivate func rows(_ table: String, _ connection: any DatabaseConnection, _ schema: String = "shop") async throws -> [[String?]] {
        let columns = try await connection.describe(self.table(table, schema)).columns.map(\.name).filter { !["version", "touched"].contains($0) }
        let values = columns.flatMap { name -> [String] in
            let column = SQLServerConnection.bracketed(name)
            switch name {
            case "any_one":
                return [
                    "convert(varchar(max), convert(varbinary(8000), any_one), 1)",
                    "concat_ws('|', " + ["BaseType", "Precision", "Scale", "MaxLength", "Collation"].map { "convert(nvarchar(128), sql_variant_property(any_one, '\($0)'))" }
                        .joined(separator: ", ") + ")",
                ]
            case "doc", "typed": return ["convert(nvarchar(max), \(column))"]
            case "tx", "ntx": return ["convert(varchar(max), convert(varbinary(max), convert(nvarchar(max), \(column))), 1)"]
            case "img": return ["convert(varchar(max), convert(varbinary(max), \(column)), 1)"]
            case "f", "r": return ["convert(varchar(max), convert(binary(8), convert(float, \(column))), 1)"]
            case "dec38", "num", "cash", "coins", "guid", "flat", "round", "node", "id", "parent", "t1", "s2", "b8", "flag", "thin", "twice": return [column]
            default: return ["convert(varchar(max), convert(varbinary(max), \(column)), 1)"]
            }
        }
        let name = SQLServerConnection.qualified(schema, table)
        return try #require(try await connection.run("select \(values.joined(separator: ", ")) from \(name) order by id", rowLimit: 1000).first).rows
    }

    fileprivate static let every = "Every ] type"

    @Test(arguments: Servers.all) func aTableOfEveryTypeComesBackFromItsExport(_ server: String) async throws {
        try await withDatabases(server, 2) { databases, _ in
            let (first, second) = (try await connect(server, database: databases[0]), try await connect(server, database: databases[1]))
            _ = try await first.run(Self.everyType, rowLimit: 1)
            _ = try await second.run(Self.everyType.components(separatedBy: "\nGO\n").prefix(3).joined(separator: "\nGO\n"), rowLimit: 1)
            let every = table(Self.every, "shop")
            let wanted = try await rows(Self.every, first)
            #expect(wanted.count == 32)

            let whole = try await exported(every, structure: true) { try await connect(server, database: databases[0]) }
            // `sqlcmd` would put a variable's value there.
            #expect(!whole.contains("$("))
            // Dates are read the other way round, and names can be in quotes all the same.
            do { _ = try await second.run("set dateformat dmy; set quoted_identifier off\nGO\n" + whole, rowLimit: 1) } catch {
                Issue.record("\(error)\n\(whole.prefix(6000))")
            }
            let loaded = try await rows(Self.every, second)
            for (one, other) in zip(wanted, loaded) { #expect(one == other) }
            #expect(loaded.count == wanted.count)
            #expect(try await second.ddl(for: every) == first.ddl(for: every))
            // The trigger was not there yet, and the number goes on past the row that was deleted.
            #expect(try await second.run("select sum(touched) from shop.[Every ]] type]", rowLimit: 1).first?.rows == [["0"]])
            let next = "insert shop.[Every ]] type] (t1, flag) values (1, 1); select max(id) from shop.[Every ]] type]"
            #expect(try await second.run(next, rowLimit: 1).last?.rows == [["215"]])

            // The rows alone, for the table that is there: row 10 refers to 20, which comes later.
            let data = try await exported(every, structure: false) { try await connect(server, database: databases[0]) }
            #expect(!data.contains("CREATE TABLE [") && !data.contains("DBCC"))
            _ = try await second.run("delete shop.[Every ]] type]; disable trigger shop.touching on shop.[Every ]] type]", rowLimit: 1)
            do { _ = try await second.run(data, rowLimit: 1) } catch { Issue.record("\(error)") }
            #expect(try await rows(Self.every, second) == wanted)
            #expect(try await second.run("select is_disabled, is_not_trusted from sys.foreign_keys", rowLimit: 9).first?.rows == [["0", "0"]])
            await first.close()
            await second.close()
        }
    }

    /// The other tables of `tables`, each with a row or two where it takes them.
    @Test(arguments: Servers.all) func lessUsualTablesAreExported(_ server: String) async throws {
        try await withDatabases(server, 2) { databases, _ in
            let (first, second) = (try await connect(server, database: databases[0]), try await connect(server, database: databases[1]))
            let ground = Self.ground + "\nGO\ncreate schema shop"
            for connection in [first, second] { _ = try await connection.run(ground, rowLimit: 1) }
            let filled = [
                "parted": "(year, id, note) values (2023, 1, 'a'), (2025, 2, null)", "facts": "values (1, 2.5)", "documents": "values (1, '<a><b/></a>')",
                "prices": "(id, price) values (1, 2)", "people": "(id, name) values (1, N'Zoé')", "bound": "values (1, 2)",
            ]
            for (name, script) in Self.tables where filled[name] != nil {
                _ = try await first.run(script + "\nGO\ninsert sales.\(name) \(filled[name]!)", rowLimit: 1)
                let text = try await exported(table(name, "sales"), structure: true) { try await connect(server, database: databases[0]) }
                do { _ = try await second.run(text, rowLimit: 1) } catch {
                    Issue.record("\(name): \(error)\n\(text)")
                    continue
                }
                #expect(try await second.ddl(for: table(name, "sales")) == first.ddl(for: table(name, "sales")))
                let count = "select count(*) from sales.\(name)"
                #expect(try await second.run(count, rowLimit: 1).first?.rows == first.run(count, rowLimit: 1).first?.rows, "\(name)")
            }
            // The set has the values of the others, and an INSERT takes one or the other.
            _ = try await first.run("""
                create table shop.thin (id int, a int sparse, b varchar(9) sparse, every_one xml column_set for all_sparse_columns)
                insert shop.thin (id, a, b) values (1, 2, null), (2, null, 'x'), (3, null, null)
                create table shop.likes (w int) as edge
                """, rowLimit: 1)
            let thin = try await exported(table("thin", "shop"), structure: true) { try await connect(server, database: databases[0]) }
            _ = try await second.run(thin, rowLimit: 1)
            #expect(try await second.run("select id, a, b from shop.thin order by id", rowLimit: 9).first?.rows == [["1", "2", nil], ["2", nil, "x"], ["3", nil, nil]])
            await #expect(throws: DatabaseError.self) {
                try await exported(table("likes", "shop"), structure: true) { try await connect(server, database: databases[0]) }
            }
            await first.close()
            await second.close()
        }
    }

    /// It is read in a transaction only with a hint, and made in none.
    @Test(arguments: Servers.all) func aTableInMemoryIsExportedAndNotDuplicated(_ server: String) async throws {
        try await withDatabases(server) { databases, master in
            let folder = try await master.run("select cast(serverproperty('InstanceDefaultDataPath') as nvarchar(200))", rowLimit: 1).first?.rows.first?[0] ?? ""
            _ = try await master.run("""
                alter database [\(databases[0])] add filegroup memory contains memory_optimized_data
                GO
                alter database [\(databases[0])] add file (name = 'memory', filename = '\(folder)\(databases[0])_m') to filegroup memory
                """, rowLimit: 1)
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.quick (id int identity(1, 1) not null primary key nonclustered, up int null constraint fk_up references dbo.quick (id), note nvarchar(20), index ix_note (note), constraint ck_id check (id > 0))
                  with (memory_optimized = on)
                GO
                insert dbo.quick (note) values (N'a'), (N'é')
                """, rowLimit: 1)
            let text = try await exported(table("quick"), structure: true) { try await connect(server, database: databases[0]) }
            #expect(!text.contains("The last number"))
            _ = try await connection.run("insert dbo.quick (note) values (N'gone'); delete dbo.quick where id = 3", rowLimit: 1)
            #expect(try await exported(table("quick"), structure: true) { try await connect(server, database: databases[0]) }.contains("-- The last number the original gave out is 3,"))
            _ = try await connection.run("drop table dbo.quick\nGO\n" + text, rowLimit: 1)
            let rows = "select id, note from dbo.quick order by id"
            #expect(try await connection.run(rows, rowLimit: 9).first?.rows == [["1", "a"], ["2", "é"]])
            #expect(try await connection.run("select is_not_trusted from sys.check_constraints", rowLimit: 9).first?.rows == [["0"]])
            let data = try await exported(table("quick"), structure: false) { try await connect(server, database: databases[0]) }
            // The rows are there already.
            await #expect(throws: DatabaseError.self) { try await connection.run(data, rowLimit: 1) }
            #expect(try await connection.run("select is_disabled, is_not_trusted from sys.foreign_keys", rowLimit: 9).first?.rows == [["0", "0"]])
            _ = try await connection.run("delete dbo.quick\nGO\n" + data, rowLimit: 1)
            #expect(try await connection.run(rows, rowLimit: 9).first?.rows == [["1", "a"], ["2", "é"]])
            #expect(try await connection.run("select is_disabled from sys.foreign_keys", rowLimit: 9).first?.rows == [["0"]])
            await #expect { try await connection.script(duplicating: table("quick"), as: .init(name: "other", includesRows: true)) } throws: {
                ($0 as? DatabaseError)?.message.contains("memory-optimized") == true
            }
            await connection.close()
        }
    }

    /// The types that came with SQL Server 2025.
    @Test(arguments: Servers.all) func newerTypesAreExported(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            defer { Task { await connection.close() } }
            guard try await connection.run("select count(*) from sys.types where name in ('json', 'vector')", rowLimit: 1).first?.rows == [["2"]] else { return }
            _ = try await connection.run("""
                create table dbo.newer (id int, doc json, place vector(3))
                insert dbo.newer values (1, N'{"a":"it''s é"}', '[1, -0.1, 3e10]'), (2, null, null)
                """, rowLimit: 1)
            let rows = "select id, cast(doc as nvarchar(max)), cast(place as nvarchar(max)) from dbo.newer order by id"
            let wanted = try await connection.run(rows, rowLimit: 9).first?.rows
            let text = try await exported(table("newer"), structure: true) { try await connect(server, database: databases[0]) }
            _ = try await connection.run("drop table dbo.newer\nGO\n" + text, rowLimit: 1)
            #expect(try await connection.run(rows, rowLimit: 9).first?.rows == wanted)
        }
    }

    /// Empty, but its numbers go on: the first row of a new table would take the last number again.
    @Test(arguments: Servers.all) func theNumbersOfAnEmptyTableGoOn(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.gone (id int identity(10, 5), n int); insert dbo.gone (n) values (1), (2); delete dbo.gone
                create table dbo.never (id int identity(10, 5), n int)
                create table dbo.told (id int identity(10, 5), n int); dbcc checkident ('dbo.told', reseed, 1000)
                create table dbo.cut (id int identity(10, -5), n int); insert dbo.cut (n) values (1); truncate table dbo.cut; dbcc checkident ('dbo.cut', reseed, 1000)
                create table dbo.full_up (id tinyint identity(255, 1), n int); insert dbo.full_up (n) values (1); delete dbo.full_up
                create table dbo.full_down (id decimal(38) identity(-99999999999999999999999999999999999999, -1), n int); insert dbo.full_down (n) values (1); delete dbo.full_down
                """, rowLimit: 1)
            // After the last number there is no next one.
            for (name, next) in [("gone", "20"), ("never", "10"), ("told", "1000"), ("cut", "1000"), ("full_up", "255"), ("full_down", "-" + String(repeating: "9", count: 38))] {
                let text = try await exported(table(name), structure: true) { try await connect(server, database: databases[0]) }
                let copy = try await connection.script(duplicating: table(name), as: .init(name: "copy_of_" + name, includesRows: true))
                _ = try await connection.run(copy.create + "\nGO\ndrop table dbo.\(name)\nGO\n" + text, rowLimit: 1)
                for name in [name, "copy_of_" + name] {
                    #expect(try await connection.run("insert dbo.\(name) (n) values (1); select id from dbo.\(name)", rowLimit: 1).last?.rows == [[next]], "\(name)")
                }
            }
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func aForeignKeyIsAsItWasAfterTheRows(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.makers (id int primary key); insert dbo.makers values (1)
                create table dbo.cars (id int primary key, a int constraint fk_on references dbo.makers, b int, c int)
                insert dbo.cars values (1, 1, 9, 9)
                alter table dbo.cars with nocheck add constraint fk_old foreign key (b) references dbo.makers (id)
                alter table dbo.cars with nocheck add constraint fk_off foreign key (c) references dbo.makers (id)
                alter table dbo.cars nocheck constraint fk_off
                """, rowLimit: 1)
            let state = "select name, is_disabled, is_not_trusted from sys.foreign_keys order by name"
            let before = try await connection.run(state, rowLimit: 9).first?.rows
            #expect(before == [["fk_off", "1", "1"], ["fk_old", "0", "1"], ["fk_on", "0", "0"]])
            let text = try await exported(table("cars"), structure: false) { try await connect(server, database: databases[0]) }
            // The server does not trust fk_old, but refuses a row that refers to nothing all the same.
            _ = try await connection.run("delete dbo.cars", rowLimit: 1)
            await #expect { try await connection.run(text, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" }
            _ = try await connection.run("alter table dbo.cars nocheck constraint fk_old\nGO\n" + text + "\nGO\nalter table dbo.cars with nocheck check constraint fk_old", rowLimit: 1)
            #expect(try await connection.run(state, rowLimit: 9).first?.rows == before)
            #expect(try await connection.run("select * from dbo.cars", rowLimit: 9).first?.rows == [["1", "1", "9", "9"]])
            // A table without the keys takes the rows as well.
            _ = try await connection.run("drop table dbo.cars; create table dbo.cars (id int, a int, b int, c int)\nGO\n" + text, rowLimit: 1)
            // One that refers to nothing is refused.
            _ = try await connection.run("alter table dbo.cars add constraint fk_on foreign key (a) references dbo.makers; delete dbo.cars; delete dbo.makers", rowLimit: 1)
            await #expect { try await connection.run(text, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" }
            await connection.close()
        }
    }

    /// The state is up to the table the rows go to, and not to the one they are from.
    @Test(arguments: Servers.all) func aForeignKeyKeepsTheStateOfTheTableTheRowsGoTo(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.makers (id int primary key); insert dbo.makers values (1)
                create table dbo.cars (id int primary key, a int, up int constraint fk_up references dbo.cars)
                insert dbo.cars values (1, 1, 2), (2, 1, null)
                alter table dbo.cars with nocheck add constraint fk_a foreign key (a) references dbo.makers (id)
                """, rowLimit: 1)
            let state = "select name, is_disabled, is_not_trusted from sys.foreign_keys order by name"
            func text() async throws -> String { try await exported(table("cars"), structure: false) { try await connect(server, database: databases[0]) } }
            let good = try await text()
            _ = try await connection.run("alter table dbo.cars nocheck constraint fk_a; insert dbo.cars values (3, 9, null); alter table dbo.cars check constraint fk_a", rowLimit: 1)
            let bad = try await text()
            // The server trusts the key there, and still does after: the row that refers to nothing is refused.
            _ = try await connection.run("delete dbo.cars; alter table dbo.cars with check check constraint fk_a", rowLimit: 1)
            _ = try await connection.run(good, rowLimit: 1)
            #expect(try await connection.run(state, rowLimit: 9).first?.rows == [["fk_a", "0", "0"], ["fk_up", "0", "0"]])
            _ = try await connection.run("delete dbo.cars", rowLimit: 1)
            await #expect { try await connection.run(bad, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" }
            // Off there, off after.
            _ = try await connection.run("delete dbo.cars; alter table dbo.cars nocheck constraint all\nGO\n" + bad, rowLimit: 1)
            #expect(try await connection.run(state, rowLimit: 9).first?.rows == [["fk_a", "1", "1"], ["fk_up", "1", "1"]])
            #expect(try await connection.run("select count(*) from dbo.cars", rowLimit: 9).first?.rows == [["3"]])
            await connection.close()
        }
    }

    /// The keys are as they were after it, and so is the next load.
    @Test(arguments: Servers.all) func aLoadThatFailsLeavesNothing(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.staff (id int primary key, boss int, constraint fk_boss foreign key (boss) references dbo.staff)
                insert dbo.staff values (1, 3), (2, 1), (3, null)
                """, rowLimit: 1)
            let state = "select is_disabled, is_not_trusted from sys.foreign_keys; select count(*) from dbo.staff; select @@trancount"
            func isAs(_ rows: String, _ comment: Comment) async throws {
                #expect(try await connection.run(state, rowLimit: 9).map(\.rows) == [[["0", "0"]], [[rows]], [["0"]]], comment)
            }
            let good = try await exported(table("staff"), structure: false) { try await connect(server, database: databases[0]) }
            // One row is there already.
            _ = try await connection.run("delete dbo.staff where id < 3", rowLimit: 1)
            await #expect { try await connection.run(good, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "2627" }
            try await isAs("1", "rows that are there")
            _ = try await connection.run("delete dbo.staff", rowLimit: 1)
            _ = try await connection.run(good, rowLimit: 1)
            try await isAs("3", "loaded again")
            // A row without the one it refers to, as the first rows of a table can be.
            _ = try await connection.run("alter table dbo.staff nocheck constraint fk_boss; update dbo.staff set boss = 9 where id = 2", rowLimit: 1)
            let bad = try await exported(table("staff"), structure: false) { try await connect(server, database: databases[0]) }
            _ = try await connection.run("delete dbo.staff; alter table dbo.staff with check check constraint fk_boss", rowLimit: 1)
            await #expect { try await connection.run(bad, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" }
            try await isAs("0", "refers to nothing")
            // The key is off where the rows are from, and has another name where they go.
            _ = try await connection.run("exec sp_rename 'dbo.fk_boss', 'fk_boss_copy', 'OBJECT'\nGO\n" + bad.replacingOccurrences(of: ", 9)", with: ", 3)"), rowLimit: 1)
            try await isAs("3", "another name")
            await connection.close()
        }
    }

    /// The server checks new rows by it all the same.
    @Test(arguments: Servers.all) func aKeyThatIsNotTrustedIsNoWayIn(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            func file(_ name: String) async throws -> String { try await exported(table(name), structure: false) { try await connect(server, database: databases[0]) } }
            _ = try await connection.run("""
                create table dbo.staff (id int, [de'p ]] t] int, boss int, primary key (id, [de'p ]] t]), constraint [fk 'b' ]]] foreign key (boss, [de'p ]] t]) references dbo.staff)
                insert dbo.staff values (1, 1, 2), (2, 1, null), (3, 1, 1)
                create table dbo.copied (id int primary key, up int constraint fk_up references dbo.copied not for replication); insert dbo.copied values (1, 2), (2, null)
                """, rowLimit: 1)
            let (good, copied) = (try await file("staff"), try await file("copied"))
            let (bad, badCopied) = (good.replacingOccurrences(of: "(3, 1, 1)", with: "(3, 1, 9)"), copied.replacingOccurrences(of: "(1, 2)", with: "(1, 9)"))
            #expect(bad != good && badCopied != copied)
            let state = "select distinct is_disabled, is_not_trusted from sys.foreign_keys; select count(*) from dbo.staff; select count(*) from dbo.copied"
            func isAs(_ staff: String, _ others: String, _ comment: Comment) async throws {
                #expect(try await connection.run(state, rowLimit: 9).map(\.rows) == [[["0", "1"]], [[staff]], [[others]]], comment)
            }
            let distrust = "alter table dbo.staff nocheck constraint all; alter table dbo.staff with nocheck check constraint all"
            _ = try await connection.run("delete dbo.copied; delete dbo.staff; " + distrust, rowLimit: 1)
            for text in [bad, badCopied] { await #expect { try await connection.run(text, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" } }
            try await isAs("0", "0", "refused")
            _ = try await connection.run(good, rowLimit: 1)
            _ = try await connection.run(copied, rowLimit: 1)
            try await isAs("3", "2", "loaded")
            // One that was there before is none of the file's.
            _ = try await connection.run("delete dbo.staff; alter table dbo.staff nocheck constraint all; insert dbo.staff values (7, 7, 9); " + distrust, rowLimit: 1)
            await #expect { try await connection.run(bad, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" }
            _ = try await connection.run(good, rowLimit: 1)
            try await isAs("4", "2", "beside one that refers to nothing")
            await connection.close()
        }
    }

    /// Whatever goes wrong, the session and the table are as they were, and the next file loads.
    @Test(arguments: Servers.all) func aFileThatFailsChangesNothingAround(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let (connection, other) = (try await connect(server, database: databases[0]), try await connect(server, database: databases[0]))
            _ = try await connection.run("""
                create table dbo.staff (id int identity primary key, boss int constraint fk_boss references dbo.staff); insert dbo.staff values (2), (null)
                create table dbo.plain (id int identity primary key, n int); insert dbo.plain values (5)
                create table dbo.notes (n int)
                """, rowLimit: 1)
            func file(_ name: String) async throws -> String { try await exported(table(name), structure: false) { try await connect(server, database: databases[0]) } }
            let (staff, plain) = (try await file("staff"), try await file("plain"))
            // The rows are there already.
            _ = try await connection.run("delete dbo.plain; set xact_abort off; begin transaction; insert dbo.notes values (1)", rowLimit: 1)
            await #expect { try await connection.run(staff, rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "2627" }
            #expect(await connection.isInTransaction())
            _ = try await connection.run("commit\nGO\n" + plain, rowLimit: 1)
            #expect(try await connection.run("select (select count(*) from dbo.notes), (select count(*) from dbo.plain)", rowLimit: 1).first?.rows == [["1", "1"]])
            // A batch of rows that cannot be read.
            _ = try await connection.run("delete dbo.staff; set xact_abort on", rowLimit: 1)
            await #expect(throws: DatabaseError.self) { try await connection.run(staff.replacingOccurrences(of: "VALUES", with: "VALUES,"), rowLimit: 1) }
            #expect(await !connection.isInTransaction())
            _ = try await connection.run(staff, rowLimit: 1)
            #expect(try await connection.run("select @@options & 16384, count(*) from dbo.staff", rowLimit: 1).first?.rows == [["16384", "2"]])
            // `sqlcmd` goes on with the next batch.
            _ = try await connection.run("delete dbo.staff", rowLimit: 1)
            var codes: [String?] = []
            for batch in staff.replacingOccurrences(of: "VALUES", with: "VALUES,").components(separatedBy: "\nGO\n") {
                do { _ = try await connection.run(batch, rowLimit: 1) } catch { codes.append((error as? DatabaseError)?.code) }
            }
            #expect(codes == ["102"])
            _ = try await connection.run("create trigger dbo.careful on dbo.staff after insert as raiserror('careful', 16, 1)", rowLimit: 1)
            await #expect(throws: DatabaseError.self) { try await connection.run("set xact_abort off\nGO\n" + staff, rowLimit: 1) }
            #expect(await !connection.isInTransaction())
            #expect(try await other.run("set lock_timeout 2000; select count(*) from dbo.staff", rowLimit: 1).last?.rows == [["0"]])
            #expect(try await connection.run("select is_disabled, is_not_trusted from sys.foreign_keys", rowLimit: 9).first?.rows == [["0", "0"]])
            await connection.close()
            await other.close()
        }
    }

    /// In more than one batch, each row refers to a later one.
    @Test(arguments: Servers.all) func manyRowsReferToLaterOnes(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.chain (id int primary key, next int references dbo.chain)
                insert dbo.chain select n, nullif(n + 1, 2501) from (select top 2500 row_number() over (order by (select 1)) n from sys.all_columns a, sys.all_columns b) x
                """, rowLimit: 1)
            let text = try await exported(table("chain"), structure: false) { try await connect(server, database: databases[0]) }
            _ = try await connection.run("delete dbo.chain\nGO\n" + text, rowLimit: 1)
            #expect(try await connection.run("select count(*), sum(next) from dbo.chain", rowLimit: 1).first?.rows == [["2500", "3126249"]])
            await connection.close()
        }
    }

    /// An INSERT in the middle of a batch fails, and the client goes on with the next one.
    @Test(arguments: Servers.all) func aMissingInsertLoadsNothing(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.staff (id int primary key, n tinyint, boss int references dbo.staff)
                insert dbo.staff select value, 77, null from (values (1), (2), (3), (4), (5), (6), (7), (8), (9)) v(value)
                """, rowLimit: 1)
            let text = try await exported(table("staff"), structure: false) { try await connect(server, database: databases[0]) }
            let broken = text.replacingOccurrences(of: "(5, 77,", with: "(5, 777,")
            #expect(broken != text)
            _ = try await connection.run("delete dbo.staff", rowLimit: 1)
            var codes: [String?] = []
            for batch in broken.components(separatedBy: "\nGO\n") {
                do { _ = try await connection.run(batch, rowLimit: 1) } catch { codes.append((error as? DatabaseError)?.code) }
            }
            #expect(codes == ["220"])
            #expect(try await connection.run("select count(*) from dbo.staff", rowLimit: 1).first?.rows == [["0"]])
            _ = try await connection.run(text, rowLimit: 1)
            #expect(try await connection.run("select count(*) from dbo.staff", rowLimit: 1).first?.rows == [["9"]])
            await connection.close()
        }
    }

    /// The server trusts a check that a row fitted when it was written.
    @Test(arguments: Servers.all) func aCheckThatARowNoLongerFitsIsNotTrusted(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.latest (day date); insert dbo.latest values ('2000-01-01')
                GO
                create function dbo.day() returns date as begin return (select day from dbo.latest) end
                GO
                create table dbo.codes (id int identity(1, 1) primary key, until date, n int, constraint [ck 'day' ]]] check (until > dbo.day()), constraint ck_n check (n > 0))
                insert dbo.codes values ('2001-01-01', 1), ('2003-01-01', null); update dbo.latest set day = '2002-01-01'
                """, rowLimit: 1)
            func state(_ table: String) async throws -> [[String?]]? {
                try await connection.run("select is_not_trusted, is_disabled from sys.check_constraints where parent_object_id = object_id('dbo.\(table)') order by name", rowLimit: 9).first?.rows
            }
            #expect(try await state("codes") == [["0", "0"], ["0", "0"]])
            let copy = try await connection.script(duplicating: table("codes"), as: .init(name: "copied", includesRows: true))
            _ = try await connection.run(copy.create, rowLimit: 1)
            let text = try await exported(table("codes"), structure: true) { try await connect(server, database: databases[0]) }
            _ = try await connection.run("drop table dbo.codes\nGO\n" + text, rowLimit: 1)
            for name in ["codes", "copied"] {
                #expect(try await state(name) == [["1", "0"], ["0", "0"]], "\(name)")
                #expect(try await connection.run("select count(*) from dbo.\(name)", rowLimit: 1).first?.rows == [["2"]], "\(name)")
                await #expect { try await connection.run("insert dbo.\(name) values ('2001-01-01', 1)", rowLimit: 1) } throws: { ($0 as? DatabaseError)?.code == "547" }
            }
            await connection.close()
        }
    }

    /// The server keeps the key, but makes no other like it.
    @Test(arguments: Servers.all) func aKeyToAnotherTablesDisabledIndexIsLeftOut(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.parent (id int primary key, code int constraint uq_code unique); insert dbo.parent values (1, 5)
                create table dbo.child (id int identity(1, 1) primary key, code int constraint fk_code references dbo.parent (code), up int constraint fk_up references dbo.parent)
                insert dbo.child values (5, 1); alter index uq_code on dbo.parent disable
                """, rowLimit: 1)
            await #expect { try await connection.script(duplicating: table("child"), as: .init(name: "copied", includesRows: true, parts: [.foreignKeys])) } throws: {
                let message = ($0 as? DatabaseError)?.message
                return message?.contains("fk_code") == true && message?.contains("uq_code") == true
            }
            _ = try await connection.run(try await connection.script(duplicating: table("child"), as: .init(name: "copied", includesRows: true)).create, rowLimit: 1)
            let text = try await exported(table("child"), structure: true) { try await connect(server, database: databases[0]) }
            #expect(text.contains("-- Not written: the foreign key fk_code"))
            _ = try await connection.run("drop table dbo.child\nGO\n" + text, rowLimit: 1)
            #expect(try await connection.run("select name, is_not_trusted from sys.foreign_keys", rowLimit: 9).first?.rows == [["fk_up", "0"]])
            #expect(try await connection.run("select * from dbo.child", rowLimit: 9).first?.rows == [["1", "5", "1"]])
            await connection.close()
        }
    }

    /// More than a row or a table takes, were they not sparse.
    @Test(arguments: Servers.all) func aTableOfManySparseColumnsRefersToItself(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            func columns(_ count: Int, _ type: String) -> String { (1...count).map { "c\($0) \(type) sparse" }.joined(separator: ", ") }
            _ = try await connection.run("""
                create table dbo.long (id int primary key, parent int references dbo.long, \(columns(520, "uniqueidentifier")))
                insert dbo.long (id, parent, c520) values (1, 2, '00000000-0000-0000-0000-000000000007'), (2, null, null)
                create table dbo.wide (id int primary key, parent int references dbo.wide, \(columns(1100, "int")), every_one xml column_set for all_sparse_columns)
                insert dbo.wide (id, parent, c1100) values (1, 2, 7), (2, null, null)
                """, rowLimit: 1)
            for (name, last) in [("long", "c520"), ("wide", "c1100")] {
                let rows = "select id, parent, convert(varchar(40), \(last)) from dbo.\(name) order by id"
                let before = try await connection.run(rows, rowLimit: 9).first?.rows
                #expect(before?.count == 2)
                let text = try await exported(table(name), structure: false) { try await connect(server, database: databases[0]) }
                _ = try await connection.run("delete dbo.\(name)\nGO\n" + text, rowLimit: 1)
                #expect(try await connection.run(rows, rowLimit: 9).first?.rows == before, "\(name)")
            }
            await connection.close()
        }
    }

    /// The server tells a login that may only read that a column is computed, but not how.
    @Test(arguments: Servers.all) func aHiddenExpressionIsNoPlainColumn(_ server: String) async throws {
        try await withLogin(server) { databases, owner, login in
            _ = try await owner.run("""
                alter role db_datareader add member u
                create table dbo.staff (id int identity primary key, boss int references dbo.staff, n int, twice as n * 2)
                insert dbo.staff (boss, n) values (2, 1), (null, 2)
                """, rowLimit: 1)
            func text(_ structure: Bool) async throws -> String {
                try await exported(table("staff"), structure: structure) { try await connect(server, database: databases[0], user: login) }
            }
            let data = try await text(false)
            _ = try await owner.run("delete dbo.staff\nGO\n" + data, rowLimit: 1)
            #expect(try await owner.run("select * from dbo.staff order by id", rowLimit: 9).first?.rows == [["1", "2", "1", "2"], ["2", nil, "2", "4"]])
            await #expect { try await text(true) } throws: { "\($0)".contains("twice is computed") }
            let connection = try await connect(server, database: databases[0], user: login)
            #expect(try await connection.ddl(for: table("staff")).contains("-- Not written: that the column twice is computed"))
            await connection.close()
        }
    }

    /// As `sqlcmd` does, which goes on after an error.
    @Test(arguments: Servers.all) func aFileWithATableThatIsThereChangesNothing(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("create table dbo.jobs (id int identity primary key, n int); insert dbo.jobs (n) values (1), (2)", rowLimit: 1)
            let text = try await exported(table("jobs"), structure: true) { try await connect(server, database: databases[0]) }
            _ = try await connection.run("delete dbo.jobs; set identity_insert dbo.jobs on; insert dbo.jobs (id, n) values (12, 3)\nGO\nset identity_insert dbo.jobs off", rowLimit: 1)
            var codes: [String?] = []
            for batch in text.components(separatedBy: "\nGO\n") {
                do { _ = try await connection.run(batch, rowLimit: 1) } catch { codes.append((error as? DatabaseError)?.code) }
            }
            #expect(codes == ["2714"])
            let next = "insert dbo.jobs (n) values (4); select id, n from dbo.jobs order by id"
            #expect(try await connection.run(next, rowLimit: 9).last?.rows == [["12", "3"], ["13", "4"]])
            await connection.close()
        }
    }

    /// Switched off, a unique one takes rows that it would refuse when it is made.
    @Test(arguments: Servers.all) func whatIsUniqueAndOffTakesRepeats(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.twins (id int not null, a int, b int, constraint uq_a unique nonclustered (a))
                create clustered index cx on dbo.twins (id); create unique index ux_b on dbo.twins (b); create index ix_b on dbo.twins (b)
                alter index uq_a on dbo.twins disable; alter index ux_b on dbo.twins disable
                alter table dbo.twins add up int
                GO
                alter index uq_a on dbo.twins rebuild; alter table dbo.twins add constraint fk_up foreign key (up) references dbo.twins (a)
                alter index uq_a on dbo.twins disable
                insert dbo.twins values (1, 1, 1, 9), (2, 1, 1, 1)
                """, rowLimit: 1)
            let copy = try await connection.script(duplicating: table("twins"), as: .init(name: "copied", includesRows: true, parts: [.foreignKeys]))
            _ = try await connection.run(copy.create, rowLimit: 1)
            let (ddl, text) = (
                try await connection.ddl(for: table("twins")), try await exported(table("twins"), structure: true) { try await connect(server, database: databases[0]) })
            _ = try await connection.run("drop table dbo.twins\nGO\n" + text, rowLimit: 1)
            #expect(try await connection.ddl(for: table("twins")) == ddl)
            for name in ["twins", "copied"] {
                #expect(try await connection.run("select id, a, b from dbo.\(name) order by id", rowLimit: 9).first?.rows == [["1", "1", "1"], ["2", "1", "1"]])
                let off = "select name from sys.indexes where object_id = object_id('dbo.\(name)') and is_disabled = 1 order by name"
                #expect(try await connection.run(off, rowLimit: 9).first?.rows.count == 2, "\(name)")
                let key = "select is_disabled from sys.foreign_keys where parent_object_id = object_id('dbo.\(name)')"
                #expect(try await connection.run(key, rowLimit: 9).first?.rows == [["1"]], "\(name)")
            }
            await connection.close()
        }
    }

    /// An index that is off can be one that the rows do not fit in, and have the name that a key's copy would get.
    @Test(arguments: Servers.all) func anIndexThatIsOffTakesAnyRow(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.sizes (id int constraint pk_sz primary key, long nvarchar(1500)); create index pk_sz_copy on dbo.sizes (long)
                alter index pk_sz_copy on dbo.sizes disable; insert dbo.sizes values (1, replicate(N'x', 1500))
                """, rowLimit: 1)
            for includesRows in [true, false] {
                let name = "copied_\(includesRows)"
                _ = try await connection.run(try await connection.script(duplicating: table("sizes"), as: .init(name: name, includesRows: includesRows)).create, rowLimit: 1)
                let new = try await connection.describe(table(name))
                #expect(new.primaryKey?.name.hasPrefix("pk_sz_copy_") == true && new.indexes.first { $0.name == "pk_sz_copy" }?.isInUse == false)
            }
            let (ddl, text) = (
                try await connection.ddl(for: table("sizes")), try await exported(table("sizes"), structure: true) { try await connect(server, database: databases[0]) })
            _ = try await connection.run("drop table dbo.sizes\nGO\n" + text, rowLimit: 1)
            #expect(try await connection.ddl(for: table("sizes")) == ddl)
            await connection.close()
        }
    }

    /// A user who may add rows and tables, and is no owner.
    @Test(arguments: Servers.all) func aLoginWithFewRightsLoadsAndDuplicates(_ server: String) async throws {
        try await withLogin(server) { databases, owner, login in
            _ = try await owner.run("""
                create schema work
                GO
                grant select, insert on schema::dbo to u; grant create table to u; grant alter, select, insert, references, view definition on schema::work to u
                create table dbo.makers (id int primary key); insert dbo.makers values (1)
                create table dbo.cars (id int primary key, maker int constraint fk_maker references dbo.makers); insert dbo.cars values (1, 1)
                create table work.jobs (id int identity(10, 5) primary key, n int); insert work.jobs (n) values (1), (2)
                """, rowLimit: 1)
            let data = try await exported(table("cars"), structure: false) { try await connect(server, database: databases[0]) }
            _ = try await owner.run("delete dbo.cars", rowLimit: 1)
            let connection = try await connect(server, database: databases[0], user: login)
            _ = try await connection.run(data, rowLimit: 1)
            #expect(try await connection.run("select * from dbo.cars", rowLimit: 9).first?.rows == [["1", "1"]])
            let copy = try await connection.script(duplicating: table("jobs", "work"), as: .init(name: "copied", includesRows: true))
            _ = try await connection.run(copy.create, rowLimit: 1)
            let next = "insert work.copied (n) values (3); select id, n from work.copied order by id"
            #expect(try await connection.run(next, rowLimit: 9).last?.rows == [["10", "1"], ["15", "2"], ["20", "3"]])
            await connection.close()
        }
    }

    /// The server gives NULL for the names the login may not see, and the rest of the table as it is.
    @Test(arguments: Servers.all) func whatHasAHiddenNameIsNotLeftOutInSilence(_ server: String) async throws {
        try await withLogin(server) { databases, owner, login in
            _ = try await owner.run("""
                create column master key cmk with (key_store_provider_name = 'MSSQL_CERTIFICATE_STORE', key_path = 'Current User/My/AA')
                create column encryption key cek with values (column_master_key = cmk, algorithm = 'RSA_OAEP', encrypted_value = 0x01)
                revoke view any column encryption key definition from public
                create xml schema collection dbo.shapes as N'<xsd:schema xmlns:xsd="http://www.w3.org/2001/XMLSchema"><xsd:element name="a" type="xsd:string"/></xsd:schema>'
                GO
                create table dbo.secrets (id int, ssn varchar(200) collate Latin1_General_BIN2
                  encrypted with (column_encryption_key = cek, encryption_type = deterministic, algorithm = 'AEAD_AES_256_CBC_HMAC_SHA_256'))
                create table dbo.papers (id int, doc xml(dbo.shapes))
                grant select, view definition on dbo.secrets to u; grant select, view definition on dbo.papers to u
                """, rowLimit: 1)
            let connection = try await connect(server, database: databases[0], user: login)
            for (name, word) in [("secrets", "ssn"), ("papers", "doc")] {
                await #expect { try await connection.script(duplicating: table(name), as: .init(name: "copied", includesRows: false)) } throws: {
                    ($0 as? DatabaseError)?.message.contains(word) == true
                }
            }
            for structure in [true, false] {
                await #expect(throws: DatabaseError.self) {
                    try await exported(table("secrets"), structure: structure) { try await connect(server, database: databases[0]) }
                }
            }
            #expect(try await connection.ddl(for: table("papers")).contains("schema collection of the column doc"))
            await connection.close()
        }
    }

    /// Longer than the server gives as it is, and in letters that the database's code page does not have.
    @Test(arguments: Servers.all) func aLongVariantOfAnotherCodePageStopsTheExport(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("create table dbo.long (v sql_variant); insert dbo.long select cast(replicate(cast(N'α' as nvarchar(max)), 5000) collate Greek_CI_AS as varchar(8000))", rowLimit: 1)
            await #expect { try await exported(table("long"), structure: true) { try await connect(server, database: databases[0]) } } throws: {
                "\($0)".contains("Greek_CI_AS")
            }
            await connection.close()
        }
    }

    /// With a user `u` in the database.
    private func withLogin(_ server: String, _ body: ([String], any DatabaseConnection, String) async throws -> Void) async throws {
        let login = "ttyrant_l_\(UUID().uuidString.prefix(8))"
        var failure: (any Error)?
        do {
            try await withDatabases(server) { databases, _ in
                let owner = try await connect(server, database: databases[0])
                _ = try await owner.run("create login [\(login)] with password = '\(Self.password)'; create user u for login [\(login)]", rowLimit: 1)
                try await body(databases, owner, login)
                await owner.close()
            }
        } catch { failure = error }
        let master = try await connect(server)
        for _ in 0..<20 where (try? await master.run("drop login [\(login)]", rowLimit: 1)) == nil { try await Task.sleep(for: .milliseconds(100)) }
        await master.close()
        if let failure { throw failure }
    }

    // MARK: Duplicates

    /// The trigger changes its own table by name, and so the copy's changes the copy.
    @Test(arguments: Servers.all) func aCopiedTriggerLeavesTheOriginalAlone(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.orders (id int primary key, n int, changed int not null default 0); insert dbo.orders (id, n) values (1, 1)
                GO
                create trigger dbo.stamp on dbo.orders after update as
                  if update(n) update o set changed = o.changed + 1 from dbo.orders o join inserted i on i.id = o.id
                """, rowLimit: 1)
            let copy = TableDuplicate(name: "orders_copy", includesRows: true, parts: [.triggers])
            _ = try await connection.run(try await connection.script(duplicating: table("orders"), as: copy).create, rowLimit: 1)
            _ = try await connection.run("update dbo.orders_copy set n = 2", rowLimit: 1)
            #expect(try await connection.run("select changed from dbo.orders union all select changed from dbo.orders_copy", rowLimit: 9).first?.rows == [["0"], ["1"]])
            _ = try await connection.run("create trigger dbo.loud on dbo.orders after delete as exec('update dbo.orders set n = 0')", rowLimit: 1)
            await #expect { try await connection.script(duplicating: table("orders"), as: copy) } throws: { ($0 as? DatabaseError)?.message.contains("loud") == true }
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func aCopyKeepsTheTimesOfItsPeriod(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run("""
                create table dbo.prices (id int primary key, price int, since datetime2 generated always as row start hidden not null,
                  until datetime2 generated always as row end not null, period for system_time (since, until)) with (system_versioning = on)
                GO
                insert dbo.prices (id, price) values (1, 2)
                GO
                waitfor delay '00:00:00.050'
                """, rowLimit: 1)
            let copy = try await connection.script(duplicating: table("prices"), as: .init(name: "copied", includesRows: true))
            _ = try await connection.run(copy.create, rowLimit: 1)
            let rows = { (name: String) in "select id, price, since, until from dbo.\(name)" }
            #expect(try await connection.run(rows("copied"), rowLimit: 9).first?.rows == connection.run(rows("prices"), rowLimit: 9).first?.rows)
            let hidden = "select name, is_hidden, generated_always_type from sys.columns where object_id = object_id('dbo.copied') and generated_always_type > 0 order by name"
            #expect(try await connection.run(hidden, rowLimit: 9).first?.rows == [["since", "1", "1"], ["until", "0", "2"]])
            // A row that somebody else changes after the copy has begun is in it, with a start that is later than that.
            let other = try await connect(server, database: databases[0])
            let late = try await connection.script(duplicating: table("prices"), as: .init(name: "late", includesRows: true)).create
            let insert = try #require(late.range(of: "INSERT INTO"))
            let start = try #require(late[..<insert.lowerBound].range(of: "GO\n", options: .backwards))
            _ = try await connection.run(String(late[..<start.lowerBound]), rowLimit: 1)
            _ = try await other.run("waitfor delay '00:00:00.200'; update dbo.prices set price = 3", rowLimit: 1)
            _ = try await connection.run(String(late[start.upperBound...]), rowLimit: 1)
            await other.close()
            #expect(try await connection.run(rows("late"), rowLimit: 9).first?.rows == connection.run(rows("prices"), rowLimit: 9).first?.rows)
            #expect(try await connection.run("select price from dbo.late", rowLimit: 9).first?.rows == [["3"]])
            // The start of a row that is changed right before can be rounded up to a time that is still to come.
            _ = try await connection.run("""
                create table dbo.rounded (id int primary key, n int, since datetime2(0) generated always as row start not null,
                  until datetime2(0) generated always as row end not null, period for system_time (since, until))
                GO
                while datepart(ms, sysutcdatetime()) not between 500 and 600 waitfor delay '00:00:00.010'
                insert dbo.rounded (id, n) values (1, 2)
                """, rowLimit: 1)
            _ = try await connection.run(try await connection.script(duplicating: table("rounded"), as: .init(name: "rounded_copy", includesRows: true)).create, rowLimit: 1)
            #expect(try await connection.run(rows("rounded_copy").replacingOccurrences(of: "price", with: "n"), rowLimit: 9).first?.rows
                == connection.run(rows("rounded").replacingOccurrences(of: "price", with: "n"), rowLimit: 9).first?.rows)
            _ = try await connection.run("alter table dbo.prices set (system_versioning = off)", rowLimit: 1)
            for structure in [true, false] {
                let text = try await exported(table("prices"), structure: structure) { try await connect(server, database: databases[0]) }
                #expect(text.contains("-- The times of its period"))
            }
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func aTableIsDuplicatedWithItsRows(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run(Self.everyType + "\nGO\ncreate table shop.fk_parent_copy (id int)", rowLimit: 1)
            let (every, name) = (table(Self.every, "shop"), "Copy of 'it' ]")
            let (ddl, wanted) = (try await connection.ddl(for: every), try await rows(Self.every, connection))
            let script = try await connection.script(duplicating: every, as: .init(name: name, includesRows: true, parts: [.foreignKeys, .triggers]))
            #expect(script.setup.isEmpty && script.finish.isEmpty && script.undo.isEmpty)
            do { _ = try await connection.run(script.create, rowLimit: 1) } catch { Issue.record("\(error)\n\(script.create)") }
            #expect(await !connection.isInTransaction())
            #expect(try await rows(name, connection) == wanted)
            #expect(try await connection.ddl(for: every) == ddl)
            #expect(try await rows(Self.every, connection) == wanted)

            let (old, new) = (try await connection.describe(every), try await connection.describe(table(name, "shop")))
            #expect(new.columns.map(\.name) == old.columns.map(\.name) && new.columns.map(\.type) == old.columns.map(\.type))
            #expect(new.primaryKey?.name == "pk_every_copy" && new.checks.map(\.name) == ["ck_flag_copy"] && new.comment == "it's")
            #expect(new.columns.compactMap(\.defaultName) == ["df_touched_copy"])
            // An index's name is the table's own.
            #expect(Set(new.indexes.map(\.name)) == ["pk_every_copy", "ix_filtered", "ix_off"] && new.indexes.first { $0.name == "ix_off" }?.isInUse == false)
            #expect(new.foreignKeys.map(\.name) == ["fk_parent_copy_2"] && new.foreignKeys.first?.referencedTable == name && new.foreignKeys.first?.comment == "the key")
            #expect(new.triggers.map(\.name) == ["touching_copy"] && new.triggers.first?.isEnabled == true)
            let insert = "insert shop.[Copy of 'it' ]]] (t1, flag) values (1, 1); select max(id) from shop.[Copy of 'it' ]]]"
            #expect(try await connection.run(insert, rowLimit: 1).last?.rows == [["215"]])
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func aTableIsDuplicatedWithoutWhatWasNotAskedFor(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run(Self.everyType, rowLimit: 1)
            let every = table(Self.every, "shop")
            let script = try await connection.script(duplicating: every, as: .init(name: "bare", includesRows: false))
            _ = try await connection.run(script.create, rowLimit: 1)
            let new = try await connection.describe(table("bare", "shop"))
            #expect(new.foreignKeys.isEmpty && new.triggers.isEmpty && new.checks.count == 1)
            #expect(try await connection.run("insert shop.bare (t1, flag) values (1, 1); select id from shop.bare", rowLimit: 9).last?.rows == [["10"]])
            // A name that is there is refused, and what was there stays.
            let again = try await connection.script(duplicating: every, as: .init(name: "bare", includesRows: true))
            await #expect(throws: DatabaseError.self) { try await connection.run(again.create, rowLimit: 1) }
            #expect(await !connection.isInTransaction())
            #expect(try await connection.run("select count(*) from shop.bare", rowLimit: 9).last?.rows == [["1"]])
            // So is a copy that fails at its last part: nothing of it is left.
            let late = try await connection.script(duplicating: every, as: .init(name: "late", includesRows: true, parts: [.triggers]))
            _ = try await connection.run("create synonym shop.touching_copy for shop.bare", rowLimit: 1)
            await #expect(throws: DatabaseError.self) { try await connection.run(late.create, rowLimit: 1) }
            #expect(try await connection.run("select object_id(N'shop.late'), @@trancount", rowLimit: 9).last?.rows == [[nil, "0"]])
            await connection.close()
        }
    }

    @Test(arguments: Servers.all) func lessUsualTablesAreDuplicated(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let connection = try await connect(server, database: databases[0])
            _ = try await connection.run(Self.ground, rowLimit: 1)
            for (name, script) in Self.tables where !["elsewhere"].contains(name) {
                _ = try await connection.run(script, rowLimit: 1)
                if name == "prices" { _ = try await connection.run("insert sales.prices (id, price) values (1, 2)", rowLimit: 1) }
                if name == "likes" { _ = try await connection.run("insert sales.people (id) values (1); insert sales.likes select $node_id, $node_id, '2026-01-02' from sales.people", rowLimit: 1) }
                let copy = try await connection.script(duplicating: table(name, "sales"), as: .init(name: name + "_new", includesRows: true, parts: [.foreignKeys, .triggers]))
                do { _ = try await connection.run(copy.create, rowLimit: 1) } catch { Issue.record("\(name): \(error)\n\(copy.create)") }
                let count = { (name: String) in "select count(*) from sales.\(name)" }
                #expect(try await connection.run(count(name + "_new"), rowLimit: 1).first?.rows == connection.run(count(name), rowLimit: 1).first?.rows, "\(name)")
            }
            #expect(try await !connection.ddl(for: table("prices_new", "sales")).contains("SYSTEM_VERSIONING"))
            // An index that cannot be written is no reason to make less than was asked for.
            _ = try await connection.run("create table dbo.placed (id int primary key, place geography); create spatial index ix on dbo.placed (place)", rowLimit: 1)
            await #expect { try await connection.script(duplicating: table("placed"), as: .init(name: "other", includesRows: false)) } throws: {
                ($0 as? DatabaseError)?.message.contains("spatial index ix") == true
            }
            await connection.close()
        }
    }

    /// Masks instead of values, or some rows only, must not pass for a copy.
    @Test(arguments: Servers.all) func whatTheLoginDoesNotSeeIsSaid(_ server: String) async throws {
        let login = "ttyrant_l_\(UUID().uuidString.prefix(8))"
        try await withDatabases(server) { databases, master in
            let owner = try await connect(server, database: databases[0])
            _ = try await owner.run("""
                create login [\(login)] with password = '\(Self.password)'
                create user u for login [\(login)]
                grant select, view definition on schema::dbo to u
                create table dbo.cards (id int, [a ]] card] varchar(20) masked with (function = 'default()')); insert dbo.cards values (1, '1234'), (2, '5')
                """, rowLimit: 1)
            let copy = TableDuplicate(name: "copied", includesRows: true)
            func text(_ user: String?) async throws -> String {
                try await exported(table("cards"), structure: true) { try await connect(server, database: databases[0], user: user) }
            }
            let connection = try await connect(server, database: databases[0], user: login)
            await #expect { try await connection.script(duplicating: table("cards"), as: copy) } throws: { ($0 as? DatabaseError)?.message.contains("a ] card") == true }
            #expect(try await text(login).contains("-- The values of a ] card are masked"))
            _ = try await connection.script(duplicating: table("cards"), as: .init(name: "copied", includesRows: false))
            #expect(try await !text(nil).contains("masked:"))
            _ = try await owner.run("grant unmask to u", rowLimit: 1)
            _ = try await connection.script(duplicating: table("cards"), as: copy)
            // Denied for the column alone, which a server has since 2022.
            if (try? await owner.run("deny unmask on dbo.cards ([a ]] card]) to u", rowLimit: 1)) != nil {
                await #expect { try await connection.script(duplicating: table("cards"), as: copy) } throws: { ($0 as? DatabaseError)?.message.contains("a ] card") == true }
                #expect(try await text(login).contains("-- The values of a ] card are masked"))
            }
            await connection.close()

            _ = try await owner.run("""
                create function dbo.seen(@id int) returns table with schemabinding as return select 1 ok where @id = 1
                GO
                create security policy dbo.hiding add filter predicate dbo.seen(id) on dbo.cards
                """, rowLimit: 1)
            await #expect { try await owner.script(duplicating: table("cards"), as: copy) } throws: { ($0 as? DatabaseError)?.message.contains("security policy") == true }
            #expect(try await text(nil).contains("-- A security policy filters this table."))
            // Nor without rows, as those that come later would be seen by all, nor where it only refuses changes.
            let empty = TableDuplicate(name: "copied", includesRows: false)
            await #expect { try await owner.script(duplicating: table("cards"), as: empty) } throws: { ($0 as? DatabaseError)?.message.contains("security policy") == true }
            _ = try await owner.run("drop security policy dbo.hiding\nGO\ncreate security policy dbo.hiding add block predicate dbo.seen(id) on dbo.cards", rowLimit: 1)
            await #expect { try await owner.script(duplicating: table("cards"), as: copy) } throws: { ($0 as? DatabaseError)?.message.contains("security policy") == true }
            #expect(try await !text(nil).contains("-- A security policy"))
            _ = try await owner.run("alter security policy dbo.hiding with (state = off)", rowLimit: 1)
            _ = try await owner.script(duplicating: table("cards"), as: copy)
            await owner.close()
        }
        let master = try await connect(server)
        for _ in 0..<20 where (try? await master.run("drop login [\(login)]", rowLimit: 1)) == nil { try await Task.sleep(for: .milliseconds(100)) }
        await master.close()
    }

    @Test(arguments: Servers.all) func aStoppedDuplicateLeavesNothing(_ server: String) async throws {
        try await withDatabases(server) { databases, _ in
            let (connection, other) = (try await connect(server, database: databases[0]), try await connect(server, database: databases[0]))
            _ = try await connection.run("create table dbo.held (id int identity primary key, n int); insert dbo.held (n) values (1), (2)", rowLimit: 1)
            let script = try await connection.script(duplicating: table("held"), as: .init(name: "held_copy", includesRows: true))
            // The copy waits for this one in the middle of its rows.
            _ = try await other.run("begin transaction; update dbo.held set n = 5 where id = 2", rowLimit: 1)
            let running = Task { try await connection.run(script.create, rowLimit: 1) }
            let waits = "select count(*) from sys.dm_exec_requests where blocking_session_id = @@spid"
            for _ in 0..<500 where try await other.run(waits, rowLimit: 1).first?.rows == [["0"]] { try await Task.sleep(for: .milliseconds(10)) }
            #expect(try await other.run(waits, rowLimit: 1).first?.rows == [["1"]])
            connection.cancel()
            await #expect { try await running.value } throws: { ($0 as? DatabaseError)?.kind == .canceled }
            _ = try await other.run("rollback", rowLimit: 1)
            #expect(try await connection.run("select object_id(N'dbo.held_copy'), @@trancount", rowLimit: 1).first?.rows == [[nil, "0"]])
            await connection.close()
            await other.close()
        }
    }
}

/// In the one database there is, in a schema of its own, which is all that is dropped after.
extension AzureSQLTests {
    @Test func aTableOfEveryTypeIsExportedAndDuplicated() async throws {
        let parts = try #require(Servers.azure).split(separator: "/").map(String.init)
        let settings = ConnectionSettings(["host": parts[0], "database": try #require(parts.count > 1 ? parts[1] : nil), "auth": "entra"])
        func connect() async throws -> any DatabaseConnection { try await SQLServerDriver().connect(settings) }
        let (schema, tests) = ("ttyrant_\(UUID().uuidString.prefix(8).lowercased())", SQLServerCatalogTests())
        let (connection, every) = (try await connect(), tests.table(SQLServerCatalogTests.every, schema))
        let script = SQLServerCatalogTests.everyType.replacingOccurrences(of: "dbo.shapes", with: "shop.shapes")
            .replacingOccurrences(of: "shop.", with: schema + ".").replacingOccurrences(of: "'shop'", with: "'\(schema)'")
            .replacingOccurrences(of: "create schema shop", with: "create schema \(schema)")
        #expect(!script.contains("shop"))
        var failure: (any Error)?
        do {
            _ = try await connection.run(script, rowLimit: 1)
            let (ddl, wanted) = (try await connection.ddl(for: every), try await tests.rows(every.name, connection, schema))
            #expect(wanted.count == 32)
            let copy = try await connection.script(duplicating: every, as: .init(name: "copied", includesRows: true, parts: [.foreignKeys, .triggers]))
            _ = try await connection.run(copy.create, rowLimit: 1)
            #expect(try await tests.rows("copied", connection, schema) == wanted)

            let name = SQLServerConnection.qualified(schema, every.name)
            let whole = try await exported(every, structure: true) { try await connect() }
            _ = try await connection.run("drop table \(name)\nGO\n" + whole, rowLimit: 1)
            #expect(try await tests.rows(every.name, connection, schema) == wanted)
            #expect(try await connection.ddl(for: every) == ddl)
            let data = try await exported(every, structure: false) { try await connect() }
            _ = try await connection.run("delete \(name)\nGO\n" + data, rowLimit: 1)
            #expect(try await tests.rows(every.name, connection, schema) == wanted)
        } catch { failure = error }
        for drop in ["table \(schema).copied", "table \(schema).[Every ]] type]", "xml schema collection \(schema).shapes", "type \(schema).Phone", "schema \(schema)"] {
            do { _ = try await connection.run("drop \(drop)", rowLimit: 1) } catch { if failure == nil { Issue.record("\(drop): \(error)") } }
        }
        #expect(try await connection.run("select schema_id(N'\(schema)')", rowLimit: 1).first?.rows == [[nil]])
        await connection.close()
        if let failure { throw failure }
    }
}
