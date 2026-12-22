import DatabaseDriver
import Foundation
import PostgresDriver
import Testing

/// A PostgreSQL server of the tests' own: a new data directory in the
/// temporary folder, reached over a socket there, and over TLS on
/// 127.0.0.1 with a certificate made for the run. Started for the first test that needs it and stopped when
/// the tests exit. Nil where no PostgreSQL is installed; the tests are then
/// skipped. `TTYRANT_TEST_POSTGRES_BIN` names the directory holding
/// `initdb` and `pg_ctl` when it is not one of the usual ones.
private final class TestServer: Sendable {
    static let shared = TestServer()

    let directory: String
    let port = "54329"

    var settings: ConnectionSettings {
        ConnectionSettings(["host": directory, "port": port, "user": "tester", "dbname": "postgres"])
    }

    private init?() {
        let named = ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_BIN"]
        let usual = ["18", "17", "16"].flatMap {
            ["/opt/homebrew/opt/postgresql@\($0)/bin", "/usr/local/opt/postgresql@\($0)/bin"]
        }
        let candidates = [named].compactMap { $0 } + usual + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0 + "/initdb") })
        else { return nil }

        // Short: a socket's path may not be much over a hundred characters.
        directory = NSTemporaryDirectory() + "ttyrant-pg-\(getpid())"
        try? FileManager.default.removeItem(atPath: directory)
        guard (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil,
            Self.run(bin + "/initdb", ["-D", directory + "/data", "-U", "tester", "--auth=trust", "-E", "UTF8", "--no-sync"]),
            // macOS's own openssl, so the certificate owes nothing to the libpq under test.
            Self.run(
                "/usr/bin/openssl",
                [
                    "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost",
                    "-keyout", directory + "/data/server.key", "-out", directory + "/data/server.crt",
                ]),
            (try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: directory + "/data/server.key")) != nil,
            Self.run(
                bin + "/pg_ctl",
                [
                    "-D", directory + "/data", "-l", directory + "/log", "-w",
                    "-o", "-c listen_addresses=127.0.0.1 -c ssl=on -c fsync=off -k \(directory) -p \(port)", "start",
                ])
        else { return nil }

        stopCommand = [bin + "/pg_ctl", "-D", directory + "/data", "-m", "immediate", "stop"]
        cleanupDirectory = directory
        atexit {
            if let command = stopCommand { _ = TestServer.run(command[0], Array(command.dropFirst())) }
            if let directory = cleanupDirectory { try? FileManager.default.removeItem(atPath: directory) }
        }
    }

    @discardableResult
    fileprivate static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// For the exit handler, which can hold nothing itself.
nonisolated(unsafe) private var stopCommand: [String]?
nonisolated(unsafe) private var cleanupDirectory: String?

/// CI sets `TTYRANT_TEST_POSTGRES_REQUIRED`, so a server that fails to start
/// there fails the run instead of quietly skipping every test below.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_REQUIRED"] != nil))
func aServerStartsWhereOneIsRequired() {
    #expect(TestServer.shared != nil, "TTYRANT_TEST_POSTGRES_REQUIRED is set, but no PostgreSQL server started")
}

@Suite(.enabled(if: TestServer.shared != nil, "needs a PostgreSQL installation to start a server from"))
struct PostgresDriverTests {
    private let driver = PostgresDriver()

    private func connect() async throws -> any DatabaseConnection {
        try await driver.connect(try #require(TestServer.shared).settings)
    }

    @Test func connectsAndSaysWhereItIs() async throws {
        let connection = try await connect()
        #expect(connection.summary.hasPrefix("tester@local:54329/postgres, PostgreSQL "))
        await connection.close()
    }

    @Test func aURLAloneIsEnough() async throws {
        let server = try #require(TestServer.shared)
        let host = try #require(server.directory.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let url = "postgresql://tester@\(host):\(server.port)/postgres"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        #expect(try await connection.run("select 1", rowLimit: 10).first?.rows == [["1"]])
        await connection.close()
    }

    /// libpq links the OpenSSL in Vendor/openssl, not a copy of its own:
    /// this is the test that its TLS still works.
    @Test func connectsOverTLS() async throws {
        let server = try #require(TestServer.shared)
        let url = "postgresql://tester@127.0.0.1:\(server.port)/postgres?sslmode=require"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        let row = try await connection.run(
            "select ssl, version from pg_catalog.pg_stat_ssl where pid = pg_catalog.pg_backend_pid()", rowLimit: 1
        ).first?.rows.first
        #expect(row?.first == "t")
        #expect(row?.last??.hasPrefix("TLSv1.") == true)
        await connection.close()
    }

    @Test func aServerThatIsNotThereIsAConnectionError() async throws {
        let server = try #require(TestServer.shared)
        var settings = server.settings
        settings["port"] = "1"
        let error = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(error?.kind == .connection)
        #expect(error?.message.isEmpty == false)
    }

    @Test func valuesComeAsTheTextPsqlPrintsWithTheirTypeNames() async throws {
        let connection = try await connect()
        let sql = """
            select 7 as n, 'héllo'::text as t, null::text as nothing, date '2026-12-19' as d,
                   1.50::numeric(10,2) as price, '{1,2}'::int[] as list, '{"a": 1}'::jsonb as doc, true as yes
            """
        let result = try #require(try await connection.run(sql, rowLimit: 10).first)
        #expect(result.rows == [["7", "héllo", nil, "2026-12-19", "1.50", "{1,2}", "{\"a\": 1}", "t"]])
        #expect(result.columns.map(\.name) == ["n", "t", "nothing", "d", "price", "list", "doc", "yes"])
        // The array's type is not one of the common ones: the server was asked for its name.
        #expect(
            result.columns.map(\.typeName)
                == ["integer", "text", "text", "date", "numeric", "integer[]", "jsonb", "boolean"])
        #expect(result.status == "SELECT 1")
        await connection.close()
    }

    @Test func eachStatementGivesItsOwnResult() async throws {
        let connection = try await connect()
        let results = try await connection.run(
            "create temp table t (x int); insert into t values (1), (2); select x from t order by x", rowLimit: 10)
        #expect(results.map(\.status) == ["CREATE TABLE", "INSERT 0 2", "SELECT 2"])
        #expect(results[1].rowsAffected == 2)
        #expect(results[1].columns.isEmpty)
        #expect(results[2].rows == [["1"], ["2"]])
        await connection.close()
    }

    @Test func anErrorPointsIntoTheWholeTextAndKeepsWhatRanBefore() async throws {
        let connection = try await connect()
        let sql = "select 1;\nselect * from no_such_table"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 10) }
        #expect(error?.kind == .query)
        #expect(error?.code == "42P01")
        #expect(error?.message == "relation \"no_such_table\" does not exist")
        // Counted from 1, in characters of everything that was sent.
        #expect(error?.position == 25)
        #expect(error?.resultsBefore.map(\.rows) == [[["1"]]])
        // The connection is still good.
        #expect(try await connection.run("select 2", rowLimit: 10).first?.rows == [["2"]])
        await connection.close()
    }

    @Test func aResultPastTheLimitIsCutShortAndTheQueryStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        // Left to finish, this would send a hundred million rows.
        let results = try await connection.run("select generate_series(1, 100000000)", rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.count == 1)
        #expect(results[0].rows.count == 1000)
        #expect(results[0].rows.last == ["1000"])
        #expect(results[0].isCutShort)

        let small = try await connection.run("select generate_series(1, 3)", rowLimit: 1000)
        #expect(small[0].rows.count == 3)
        #expect(!small[0].isCutShort)
        await connection.close()
    }

    @Test func aRunningQueryCanBeStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        let running = Task { try await connection.run("select pg_sleep(30)", rowLimit: 10) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(ContinuousClock.now - started < .seconds(10))
        // Stopping when nothing runs does nothing, and the connection is still good.
        connection.cancel()
        #expect(try await connection.run("select 3", rowLimit: 10).first?.rows == [["3"]])
        await connection.close()
    }

    @Test func aClosedConnectionRefusesToRun() async throws {
        let connection = try await connect()
        await connection.close()
        let error = await #expect(throws: DatabaseError.self) { try await connection.run("select 1", rowLimit: 1) }
        #expect(error?.kind == .connection)
    }

    @Test func theCatalogIsATreeOfSchemasTablesAndColumns() async throws {
        let connection = try await connect()
        _ = try await connection.run(
            """
            create schema if not exists shop;
            create table if not exists shop.orders (id bigint primary key, placed timestamptz, note varchar(40));
            create or replace view shop.recent as select id from shop.orders
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        let shop = try #require(catalog.first { $0.name == "shop" })
        #expect(shop.kind == "schema")
        #expect(shop.children.map(\.name) == ["orders", "recent"])
        #expect(shop.children.map(\.kind) == ["table", "view"])
        #expect(
            shop.children[0].children == [
                CatalogNode(name: "id", kind: "column", detail: "bigint"),
                CatalogNode(name: "placed", kind: "column", detail: "timestamp with time zone"),
                CatalogNode(name: "note", kind: "column", detail: "character varying(40)"),
            ])
        // The server's own schemas are read too, and known for what they are.
        #expect(catalog.contains { $0.name == "pg_catalog" })
        #expect(PostgresDriver().isSystemSchema("pg_catalog"))
        #expect(PostgresDriver().isSystemSchema("information_schema"))
        #expect(!PostgresDriver().isSystemSchema("shop"))
        await connection.close()
    }

    /// The schema names land in follows the search path, and is not asked
    /// in a failed transaction.
    @Test func itSaysWhichSchemaItIsIn() async throws {
        let connection = try await connect()
        #expect(await connection.currentSchema() == "public")
        _ = try await connection.run("create schema if not exists sales; set search_path = sales, public", rowLimit: 1)
        #expect(await connection.currentSchema() == "sales")
        _ = try await connection.run("begin", rowLimit: 1)
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.currentSchema() == nil)
        _ = try await connection.run("rollback; drop schema sales", rowLimit: 1)
        await connection.close()
    }

    /// What a new connection would not have: an open transaction, `SET`
    /// values, temporary tables. What the connection itself set does not count.
    @Test func itSaysWhatClosingWouldLose() async throws {
        let connection = try await connect()
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("begin", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("set search_path = public", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "has settings made with SET")
        _ = try await connection.run("create temp table scratch (x int)", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "holds temporary tables")
        await connection.close()
        #expect(await connection.reasonToStayOpen() == nil)
    }

    @Test func anEmptySchemaStillShows() async throws {
        let connection = try await connect()
        _ = try await connection.run("create schema if not exists bare", rowLimit: 1)
        let catalog = try await connection.catalog()
        #expect(catalog.first { $0.name == "bare" } == CatalogNode(name: "bare", kind: "schema"))
        await connection.close()
    }

    @Test func itListsTheServersDatabasesAndSaysWhichItIsOn() async throws {
        let connection = try await connect()
        let current = try #require(connection.database)
        let databases = try await connection.databases()
        #expect(databases.contains(current))
        #expect(databases.contains("postgres"))
        // Templates cannot be browsed into.
        #expect(!databases.contains("template0") && !databases.contains("template1"))
        #expect(databases == databases.sorted())
        await connection.close()
    }

    @Test func theDialectSaysWhatIsParticularToPostgres() {
        let dialect = driver.dialect
        #expect(dialect.hasDollarQuotedStrings)
        #expect(dialect.blockCommentsNest)
        #expect(dialect.keywords.isSuperset(of: ["select", "returning", "ilike"]))
        #expect(dialect.keywords.allSatisfy { $0 == $0.lowercased() && !$0.isEmpty })
    }

    @Test func fetchesInBatchesThroughACursorAndStopsAtTheLimit() async throws {
        let connection = try await connect()
        let batches = Batches()
        try await connection.fetch("select g as n from generate_series(1, 1203) g", batchSize: 500, limit: nil) { columns, rows in
            await batches.add(columns.map(\.name), rows)
            return true
        }
        #expect(await batches.sizes == [500, 500, 203])
        #expect(await batches.names == ["n"])
        #expect(await batches.rows.last == ["1203"])

        let limited = Batches()
        try await connection.fetch("select g from generate_series(1, 1203) g", batchSize: 500, limit: 700) { columns, rows in
            await limited.add(columns.map(\.name), rows)
            return true
        }
        #expect(await limited.sizes == [500, 200])
        // The transaction is over, and the connection still works.
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(try await connection.run("select 2", rowLimit: 10).first?.rows == [["2"]])
        await connection.close()
    }

    @Test func fetchingWritesNothing() async throws {
        let connection = try await connect()
        _ = try await connection.run("create temporary table kept (n int)", rowLimit: 0)
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.fetch("insert into kept values (1) returning n", batchSize: 500, limit: nil) { _, _ in true }
        }
        #expect(error?.kind == .query)
        #expect(try await connection.run("select count(*) from kept", rowLimit: 10).first?.rows == [["0"]])
        await connection.close()
    }

    // MARK: Descriptions and DDL

    /// A database of a test's own, dropped and made again.
    private func freshDatabase(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await connect()
        _ = try await connection.run("drop database if exists \(name) with (force)", rowLimit: 1)
        _ = try await connection.run("create database \(name)", rowLimit: 1)
        await connection.close()
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = name
        return try await driver.connect(settings)
    }

    /// Runs an object's DDL in an empty database holding only what `needs`
    /// makes, and expects the same object there. Returns the DDL.
    @discardableResult
    private func expectSame(
        _ object: CatalogObject, on original: any DatabaseConnection, in name: String, needs: String
    ) async throws -> String {
        let ddl = try await original.ddl(for: object)
        let copy = try await freshDatabase(name)
        _ = try await copy.run(needs, rowLimit: 1)
        do {
            _ = try await copy.run(ddl, rowLimit: 1)
        } catch {
            Issue.record("\(error)\n\(ddl)")
        }
        #expect(try await copy.ddl(for: object) == ddl)
        if !object.kind.isRoutine {
            #expect(try await copy.describe(object) == original.describe(object))
        }
        await copy.close()
        return ddl
    }

    private static let shopNeeds = """
        create schema shop; create schema "Odd Place";
        create type "Odd Place"."Mood" as enum ('ok', 'it''s bad');
        create table shop.customers (region int, id int, primary key (region, id));
        """

    private static let shopTable = #"""
        create function shop.touch() returns trigger language plpgsql as $$ begin new.note := 'a;b'; return new; end $$;
        create unlogged table shop."Order Lines" (
          id bigint generated always as identity (start with 100 increment by 5),
          serial_no smallserial,
          "select" text collate "C" default 'it''s \ odd' not null,
          mood "Odd Place"."Mood" default 'it''s bad',
          region int, customer int,
          price numeric(10,2) constraint price_given not null check (price > 0),
          total numeric generated always as (price * 2) stored,
          during tstzrange, note varchar(40), parent bigint,
          primary key (id) include (price),
          constraint "Unique One" unique nulls not distinct (note, region) deferrable initially deferred,
          constraint to_customer foreign key (region, customer) references shop.customers on delete cascade on update set null,
          constraint to_self foreign key (parent) references shop."Order Lines",
          constraint no_overlap exclude using gist (during with &&)
        ) with (fillfactor = 70);
        alter table shop."Order Lines" drop column parent cascade;
        alter table shop."Order Lines" add column later int default 7;
        alter table shop."Order Lines" add constraint unchecked check (later < 1000) not valid;
        create unique index by_mood on shop."Order Lines" (lower(note), price desc) include (region) where price > 5;
        create index on shop."Order Lines" using hash (region);
        create trigger "Touch It" before insert or update of note on shop."Order Lines"
          for each row when (new.note is not null) execute function shop.touch('x');
        create trigger touch_again before delete on shop."Order Lines" for each row execute function shop.touch();
        alter table shop."Order Lines" disable trigger touch_again;
        comment on table shop."Order Lines" is 'What''s in an order \ a line';
        comment on column shop."Order Lines"."select" is 'odd name';
        comment on index shop.by_mood is 'an index';
        comment on constraint to_customer on shop."Order Lines" is 'a key';
        comment on trigger "Touch It" on shop."Order Lines" is 'a trigger'
        """#

    @Test func aTableIsDescribedInFull() async throws {
        let connection = try await freshDatabase("described")
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        let table = try await connection.describe(CatalogObject(kind: .table, schema: "shop", name: "Order Lines"))

        #expect(
            table.columns.map(\.name)
                == ["id", "serial_no", "select", "mood", "region", "customer", "price", "total", "during", "note", "later"])
        let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
        #expect(columns["id"] == .init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: true)))
        #expect(columns["serial_no"]?.defaultValue == "nextval('shop.\"Order Lines_serial_no_seq\"'::regclass)")
        #expect(
            columns["select"]
                == .init(
                    name: "select", type: "text", isNullable: false, defaultValue: #"'it''s \ odd'::text"#,
                    collation: "pg_catalog.\"C\"", comment: "odd name"))
        #expect(columns["mood"]?.type == "\"Odd Place\".\"Mood\"")
        #expect(columns["price"]?.isNullable == false)
        #expect(columns["price"]?.type == "numeric(10,2)")
        guard case .expression(let total, isStored: true)? = columns["total"]?.generation else {
            Issue.record("total is not generated")
            return
        }
        #expect(total.contains("price"))
        #expect(columns["total"]?.defaultValue == nil)
        #expect(columns["later"]?.defaultValue == "7")

        #expect(table.primaryKey?.columns == ["id"])
        #expect(table.primaryKey?.definition == "PRIMARY KEY (id) INCLUDE (price)")
        #expect(table.uniqueConstraints.map(\.name) == ["Unique One"])
        #expect(table.uniqueConstraints.first?.columns == ["note", "region"])
        #expect(table.checks.map(\.name) == ["Order Lines_price_check", "unchecked"])
        #expect(table.checks.last?.expression == "(later < 1000)")
        #expect(table.foreignKeys.count == 1)
        let key = try #require(table.foreignKeys.first)
        #expect(key.name == "to_customer")
        #expect(key.columns == ["region", "customer"])
        #expect(key.referencedSchema == "shop" && key.referencedTable == "customers")
        #expect(key.referencedColumns == ["region", "id"])
        #expect(key.onDelete == "CASCADE" && key.onUpdate == "SET NULL")

        let indexes = Dictionary(uniqueKeysWithValues: table.indexes.map { ($0.name, $0) })
        #expect(indexes.count == 5)
        let byMood = try #require(indexes["by_mood"])
        #expect(byMood.parts == [.init(.expression("lower((note)::text)")), .init(.column("price"), isDescending: true)])
        #expect(byMood.includedColumns == ["region"])
        #expect(byMood.isUnique && byMood.method == "btree" && byMood.constraint == nil)
        #expect(byMood.predicate == "(price > (5)::numeric)")
        #expect(byMood.comment == "an index")
        #expect(indexes["Order Lines_region_idx"]?.method == "hash")
        #expect(indexes["Unique One"]?.constraint == "Unique One")
        #expect(indexes["no_overlap"]?.constraint == "no_overlap")

        #expect(table.triggers.map(\.name) == ["Touch It", "touch_again"])
        #expect(table.triggers.map(\.isEnabled) == [true, false])
        #expect(table.triggers[0].definition.hasPrefix("CREATE TRIGGER \"Touch It\" BEFORE INSERT OR UPDATE OF note"))
        let function = try #require(table.triggers[0].function)
        #expect(function == CatalogObject(kind: .function, schema: "shop", name: "touch", signature: ""))
        #expect(try await connection.ddl(for: function).contains("new.note := 'a;b'"))
        #expect(table.comment == #"What's in an order \ a line"#)
        #expect(table.options == [.init(id: "tablespace", label: "Tablespace", value: "pg_default")])
        await connection.close()
    }

    /// The definition runs on an empty database and gives the table back.
    @Test func aTablesDDLMakesItAgain() async throws {
        let connection = try await freshDatabase("ddl_table")
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")
        let ddl = try await expectSame(table, on: connection, in: "ddl_table_copy", needs: Self.shopNeeds)
        #expect(ddl.contains("CREATE UNLOGGED TABLE shop.\"Order Lines\" ("))
        #expect(ddl.contains("NOT VALID"))
        #expect(ddl.contains("CONSTRAINT price_given NOT NULL"))
        #expect(ddl.contains("(INCREMENT BY 5 START WITH 100)"))
        #expect(ddl.contains("DISABLE TRIGGER touch_again"))
        // One function runs both triggers, and is written once.
        #expect(ddl.components(separatedBy: "FUNCTION shop.touch()\n").count == 2)
        await connection.close()
    }

    /// A copy that showed every row would be worse than none.
    @Test func aTablesRowSecurityIsMadeAgain() async throws {
        let connection = try await freshDatabase("ddl_policies")
        // Roles are the whole server's, so they are there for the copy too.
        _ = try await connection.run(
            #"""
            create role "Row Reader"; create role row_writer;
            create table notes (id int, author name, body text);
            create policy "Own Notes" on notes using (author = current_user);
            create policy reading on notes as restrictive for select to "Row Reader", row_writer using (id > 0);
            create policy adding on notes for insert to row_writer with check (body <> 'it''s');
            create policy changing on notes for update using (id > 1) with check (id > 2);
            create policy removing on notes for delete using (false);
            comment on policy reading on notes is 'who reads';
            alter table notes enable row level security, force row level security;
            create table resting (id int); create policy later on resting using (id = 1);
            create table forced (id int); alter table forced force row level security
            """#, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        let ddl = try await expectSame(table("notes"), on: connection, in: "ddl_policies_copy", needs: "")
        for expected in [
            #"CREATE POLICY "Own Notes" ON public.notes AS PERMISSIVE FOR ALL TO PUBLIC USING ("#,
            #"CREATE POLICY reading ON public.notes AS RESTRICTIVE FOR SELECT TO "Row Reader", row_writer USING ((id > 0));"#,
            "CREATE POLICY adding ON public.notes AS PERMISSIVE FOR INSERT TO row_writer WITH CHECK (",
            "FOR UPDATE TO PUBLIC USING ((id > 1)) WITH CHECK ((id > 2));",
            "FOR DELETE TO PUBLIC USING (false);",
            "ALTER TABLE ONLY public.notes ENABLE ROW LEVEL SECURITY;",
            "ALTER TABLE ONLY public.notes FORCE ROW LEVEL SECURITY;",
            "COMMENT ON POLICY reading ON public.notes IS 'who reads';",
        ] { #expect(ddl.contains(expected), "\(expected)\n\(ddl)") }

        // Off is written as off, with the policies that wait for it.
        let resting = try await expectSame(table("resting"), on: connection, in: "ddl_policies_copy", needs: "")
        #expect(resting.contains("CREATE POLICY later") && !resting.contains("ROW LEVEL SECURITY"))
        let forced = try await expectSame(table("forced"), on: connection, in: "ddl_policies_copy", needs: "")
        #expect(forced.contains("FORCE ROW LEVEL") && !forced.contains("ENABLE ROW LEVEL"))

        // The copy hides what the original hides.
        let copy = try await freshDatabase("ddl_policies_copy")
        _ = try await copy.run(ddl, rowLimit: 1)
        let seen = try await copy.run(
            """
            insert into notes values (1, 'Row Reader', 'mine'), (2, 'row_writer', 'not mine');
            grant select on notes to "Row Reader"; set role "Row Reader"; select body from notes
            """, rowLimit: 10)
        #expect(seen.last?.rows == [["mine"]])
        await copy.close()
        await connection.close()
    }

    @Test func partitionsAndInheritedTablesAreMadeAgain() async throws {
        let parents = """
            create table events (id int not null, at date not null, kind text, primary key (id, at)) partition by range (at);
            create index on events (kind);
            create function noted() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger noting after insert on events for each row execute function noted();
            create table base (id int, label text)
            """
        let connection = try await freshDatabase("ddl_partitions")
        _ = try await connection.run(
            """
            \(parents);
            create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01');
            create table derived (extra int) inherits (base);
            alter table derived alter column label set default 'x', alter column label set not null;
            create table watchers (id int, at date, foreign key (id, at) references events)
            """, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        let whole = try await expectSame(table("events"), on: connection, in: "ddl_partitions_copy", needs: "")
        #expect(whole.contains("PARTITION BY RANGE (at)"))
        let part = try await expectSame(table("events_2026"), on: connection, in: "ddl_partitions_copy", needs: parents)
        #expect(part.contains("ATTACH PARTITION public.events_2026 FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')"))
        let derived = try await expectSame(table("derived"), on: connection, in: "ddl_partitions_copy", needs: parents)
        #expect(derived.contains("INHERITS (public.base)"))
        // The server keeps a key for each partition referred to; the user made one.
        #expect(try await connection.describe(table("watchers")).foreignKeys.count == 1)
        try await expectSame(table("watchers"), on: connection, in: "ddl_partitions_copy", needs: parents)
        await connection.close()
    }

    @Test func viewsRoutinesAndForeignTablesAreMadeAgain() async throws {
        let needs = """
            create schema shop; create type shop.size as enum ('s', 'l');
            create table shop.orders (id int primary key, note text);
            create foreign data wrapper nowhere; create server away foreign data wrapper nowhere
            """
        let connection = try await freshDatabase("ddl_others")
        _ = try await connection.run(
            #"""
            \#(needs);
            create view shop.recent with (security_barrier) as select id, note as "The Note" from shop.orders where id > 5
              with local check option;
            comment on view shop.recent is 'recent ones'; comment on column shop.recent."The Note" is 'said';
            create materialized view shop.counted as select count(*) as n from shop.orders with no data;
            create unique index counted_n on shop.counted (n);
            create function shop.add(a int, b int default 2) returns int language sql as 'select a + b';
            create function shop.add(a shop.size) returns text language sql as $$ select 'one'::text $$;
            create procedure shop.tidy(inout n int) language plpgsql as $$ begin n := 1; end $$;
            create aggregate shop.total(int) (sfunc = int4pl, stype = int);
            comment on function shop.add(int, int) is 'adds';
            create foreign table shop.far (id int options (col 'it''s') not null) server away options (place 'x y')
            """#, rowLimit: 1)

        let catalog = try await connection.catalog()
        let shop = try #require(catalog.first { $0.name == "shop" })
        #expect(
            shop.children.map { "\($0.kind) \($0.name)" } == [
                "materialized view counted", "foreign table far", "table orders", "view recent", "function add",
                "function add", "procedure tidy",
            ])
        let routines = shop.children.filter { $0.signature != nil }
        #expect(routines.map(\.signature) == ["a integer, b integer", "a shop.size", "INOUT n integer"])
        #expect(routines.prefix(2).map(\.detail) == ["integer", "text"])

        // Whatever the catalog lists, its DDL makes again.
        for node in shop.children where node.name != "orders" {
            let object = try #require(CatalogObject(node, schema: "shop"))
            let ddl = try await expectSame(object, on: connection, in: "ddl_others_copy", needs: needs)
            if node.name == "recent" { #expect(ddl.contains("security_barrier") && ddl.contains("check_option")) }
            if node.name == "counted" { #expect(ddl.contains("WITH NO DATA") && ddl.contains("counted_n")) }
            if node.signature == "a integer, b integer" {
                #expect(ddl.contains("COMMENT ON FUNCTION shop.add(a integer, b integer) IS 'adds'"))
            }
        }
        // Without its arguments an overloaded name says too little.
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.ddl(for: CatalogObject(kind: .function, schema: "shop", name: "add"))
        }
        #expect(error?.message.contains("arguments") == true)
        await connection.close()
    }

    @Test func aTemplateRunsAsItIs() async throws {
        let connection = try await freshDatabase("templates")
        _ = try await connection.run(#"create schema "My Shop""#, rowLimit: 1)
        let kinds: [CatalogObject.Kind] = [.view, .materializedView, .function, .procedure]
        for (index, kind) in kinds.enumerated() {
            let sql = try #require(driver.template(creating: kind, named: "\"My Shop\".t\(index)"))
            _ = try await connection.run(sql, rowLimit: 1)
        }
        let made = try await connection.catalog().first { $0.name == "My Shop" }?.children ?? []
        #expect(made.map(\.name) == ["t0", "t1", "t2", "t3"])
        #expect(made.map(\.kind) == kinds.map(\.rawValue))
        #expect(driver.hasSchemas && driver.template(creating: .table, named: "t") == nil)
        await connection.close()
    }

    /// Since version 17 a partition has its parent's identity column, and
    /// may not bring one of its own when it is attached.
    @Test func aPartitionLeavesTheIdentityToItsParent() async throws {
        let parent = "create table events (id bigint generated always as identity, at date) partition by range (at)"
        let connection = try await freshDatabase("ddl_identity")
        _ = try await connection.run(
            "\(parent); create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01')",
            rowLimit: 1)
        let part = CatalogObject(kind: .table, schema: "public", name: "events_2026")
        let ddl = try await expectSame(part, on: connection, in: "ddl_identity_copy", needs: parent)
        #expect(!ddl.contains("IDENTITY"))
        let whole = CatalogObject(kind: .table, schema: "public", name: "events")
        #expect(try await connection.ddl(for: whole).contains("GENERATED ALWAYS AS IDENTITY"))
        await connection.close()
    }

    /// Run in another session, whose temporary schema has another name.
    @Test func aTemporaryTableIsMadeAgain() async throws {
        func table(on connection: any DatabaseConnection) async throws -> CatalogObject {
            let schema = try await connection.run(
                "select nspname from pg_namespace where oid = pg_my_temp_schema()", rowLimit: 1).first?.rows.first?.first
            return CatalogObject(kind: .table, schema: try #require(schema ?? nil), name: "scratch")
        }
        let connection = try await freshDatabase("ddl_temporary")
        _ = try await connection.run(
            """
            create temporary table scratch (id serial, note text);
            create index by_note on scratch (note); comment on index by_note is 'an index'
            """, rowLimit: 1)
        let ddl = try await connection.ddl(for: try await table(on: connection))
        let copy = try await connect()
        _ = try await copy.run(ddl, rowLimit: 1)
        let again = try await copy.ddl(for: try await table(on: copy))
        #expect(again == ddl, "\(again)\n\(ddl)")
        await copy.close()
        await connection.close()
    }

    /// Stopped while it waits to look a table up, reading a definition must
    /// not take the user's transaction with it.
    @Test func stoppingALookupKeepsTheTransaction() async throws {
        let connection = try await freshDatabase("ddl_stopped")
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "ddl_stopped"
        let blocker = try await driver.connect(settings)
        _ = try await connection.run("create table kept (id int); begin; insert into kept values (1)", rowLimit: 1)
        _ = try await blocker.run("begin; lock table pg_catalog.pg_class in access exclusive mode", rowLimit: 1)
        let reading = Task { try await connection.ddl(for: CatalogObject(kind: .table, schema: "public", name: "kept")) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await reading.value }
        #expect(error?.kind == .canceled)
        _ = try await blocker.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select id from kept", rowLimit: 1).first?.rows == [["1"]])
        _ = try await connection.run("commit", rowLimit: 1)
        await blocker.close()
        await connection.close()
    }

    /// The server's own thousands are not read each time the panel is.
    @Test func theCatalogLeavesOutTheServersOwnRoutines() async throws {
        let connection = try await connect()
        let system = try await connection.catalog().filter { driver.isSystemSchema($0.name) }
        #expect(system.contains { $0.name == "pg_catalog" && !$0.children.isEmpty })
        #expect(system.allSatisfy { $0.children.allSatisfy { $0.signature == nil } })
        await connection.close()
    }

    /// Reading leaves the session, and the transaction it is in, alone.
    @Test func readingADefinitionLeavesTheSessionAsItWas() async throws {
        let connection = try await freshDatabase("ddl_session")
        _ = try await connection.run(
            "create table kept (id int); create function f() returns int language sql as 'select 1'", rowLimit: 1)
        // No schema: the one unqualified names land in.
        let table = CatalogObject(kind: .table, name: "kept")
        let outside = try await connection.ddl(for: table)
        #expect(outside.hasPrefix("CREATE TABLE public.kept ("))
        #expect(try await connection.ddl(for: CatalogObject(kind: .function, name: "f")).contains("public.f()"))
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await connection.currentSchema() == "public")

        _ = try await connection.run("begin; insert into kept values (1)", rowLimit: 1)
        #expect(try await connection.ddl(for: table) == outside)
        _ = try await connection.catalog()
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.currentSchema() == "public")
        _ = try await connection.run("commit", rowLimit: 1)
        #expect(try await connection.run("select id from kept", rowLimit: 1).first?.rows == [["1"]])

        let error = await #expect(throws: DatabaseError.self) {
            try await connection.describe(CatalogObject(kind: .table, schema: "public", name: "it's \\ gone"))
        }
        #expect(error?.message == "There is no table public.it's \\ gone.")
        #expect(await connection.reasonToStayOpen() == nil)
        await connection.close()
    }

    @Test func itSaysWhatItsStatementsCanDo() {
        #expect(driver.capabilities.truncateOptions == [.restartIdentity, .cascade])
        #expect(driver.capabilities.dropOptions == [.cascade])
        #expect(driver.capabilities.hasTransactionalDDL)
    }
}

/// What a query tab may write to disk. Needs no server.
struct PostgresSavableSettingsTests {
    private func saved(_ values: [String: String]) -> [String: String] {
        PostgresDriver().savable(ConnectionSettings(values)).values
    }

    @Test func dropsThePasswordField() {
        #expect(saved(["host": "db", "password": "secret"]) == ["host": "db"])
    }

    @Test func takesThePasswordOutOfAURL() {
        #expect(saved(["url": "postgresql://me:secret@db:5432/app"]) == ["url": "postgresql://me@db:5432/app"])
        #expect(saved(["url": "postgres://me:p%40ss@db/app?sslmode=require&password=secret"])
            == ["url": "postgres://me@db/app?sslmode=require"])
        #expect(saved(["url": "postgresql://db/app?password=secret"]) == ["url": "postgresql://db/app"])
        #expect(saved(["url": "postgresql://me@db/app"]) == ["url": "postgresql://me@db/app"])
    }

    @Test func takesThePasswordOutOfAConnectionString() {
        #expect(saved(["url": #"host=db password='it\'s a secret' user=me"#]) == ["url": "host=db user=me"])
        #expect(saved(["url": "host=db password = secret"]) == ["url": "host=db"])
        #expect(saved(["url": "app"]) == ["url": "app"])
    }
}


private actor Batches {
    var sizes: [Int] = []
    var names: [String] = []
    var rows: [[String?]] = []

    func add(_ names: [String], _ rows: [[String?]]) {
        sizes.append(rows.count)
        self.names = names
        self.rows += rows
    }
}