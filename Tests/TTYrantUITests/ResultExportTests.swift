import DatabaseDriver
import Foundation
import MySQLDriver
import PostgresDriver
import SQLServerDriver
import Testing
@testable import TTYrantUI

@MainActor struct ResultExportTests {
    let columns: [QueryResult.Column] = [
        .init(name: "id", typeName: "int4"), .init(name: "note", typeName: "text"),
        .init(name: "ok", typeName: "bool"), .init(name: "doc", typeName: "jsonb"), .init(name: "id", typeName: "numeric"),
    ]
    let rows: [[String?]] = [
        ["1", "plain", "t", #"{"b": 1, "a": [true, null]}"#, "1.50"],
        ["-2", "a, \"quoted\"\nline <&>", "f", nil, "NaN"],
    ]

    private func export(_ format: ResultExport, batches: [[[String?]]]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("out.\(format.fileExtension)")
        let writer = try ExportWriter(format: format, to: url)
        for batch in batches { try writer.write(columns: columns, rows: batch) }
        try writer.finish()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["out.\(format.fileExtension)"])
        return url
    }

    @Test func writesCSVQuotingOnlyWhatNeedsIt() throws {
        let url = try export(.csv, batches: [[rows[0]], [rows[1]]])
        #expect(try String(contentsOf: url, encoding: .utf8) == """
            id,note,ok,doc,id\r
            1,plain,t,"{""b"": 1, ""a"": [true, null]}",1.50\r
            -2,"a, ""quoted""
            line <&>",f,,NaN\r

            """)
    }

    @Test func writesJSONKeepingKindsAndColumnOrder() throws {
        let url = try export(.json, batches: [[rows[0]], [rows[1]]])
        #expect(try String(contentsOf: url, encoding: .utf8) == """
            [
              {
                "id": 1,
                "note": "plain",
                "ok": true,
                "doc": {"b": 1, "a": [true, null]},
                "id_2": 1.50
              },
              {
                "id": -2,
                "note": "a, \\"quoted\\"\\nline <&>",
                "ok": false,
                "doc": null,
                "id_2": "NaN"
              }
            ]

            """)
        #expect(try String(contentsOf: try export(.json, batches: []), encoding: .utf8) == "[]\n")
    }

    @Test func writesAnExcelSheetThatUnzips() throws {
        let url = try export(.excel, batches: [rows])
        let folder = url.deletingLastPathComponent().appendingPathComponent("unzipped")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", url.path, "-d", folder.path]
        try unzip.run()
        unzip.waitUntilExit()
        #expect(unzip.terminationStatus == 0)
        let sheet = try String(contentsOf: folder.appendingPathComponent("xl/worksheets/sheet1.xml"), encoding: .utf8)
        #expect(sheet.hasPrefix(XLSX.sheetStart))
        #expect(sheet.contains(#"<row><c><v>1</v></c><c t="inlineStr"><is><t xml:space="preserve">plain</t></is></c><c t="b"><v>1</v></c>"#))
        #expect(sheet.contains("line &lt;&amp;&gt;"))
        #expect(sheet.contains(#"<c/><c t="inlineStr"><is><t xml:space="preserve">NaN</t></is></c></row>"#))
        for part in ["[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/styles.xml"] {
            let data = try Data(contentsOf: folder.appendingPathComponent(part))
            #expect(XMLParser(data: data).parse(), "\(part) is not well formed")
        }
        #expect(XMLParser(data: Data(sheet.utf8)).parse())
    }

    @Test func aStoppedExportLeavesNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writer = try ExportWriter(format: .csv, to: folder.appendingPathComponent("out.csv"))
        try writer.write(columns: columns, rows: rows)
        writer.discard()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    private func inserts(
        _ columns: [QueryResult.Column], _ batches: [[[String?]]], rows: Int, driver: any DatabaseDriver = PostgresDriver(),
        insertGuard: String = ""
    ) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("out.sql")
        let writer = try ExportWriter(
            format: .sql, to: url, inserts: InsertStyle(table: "t", rowsPerStatement: rows, driver: driver, insertGuard: insertGuard))
        try writer.write(script: "BEFORE;\n")
        for batch in batches { try writer.write(columns: columns, rows: batch) }
        try writer.write(script: "AFTER;\n")
        try writer.finish()
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func aBitIsABooleanAndSmallMoneyANumber() {
        let columns: [QueryResult.Column] = [.init(name: "a", typeName: "bit"), .init(name: "b", typeName: "smallmoney"), .init(name: "c", typeName: "bit(8)")]
        #expect(ResultExport.jsonObject(["1", "2.5000", "1"], keys: ["\"a\"", "\"b\"", "\"c\""], columns: columns)
            == "  {\n    \"a\": true,\n    \"b\": 2.5000,\n    \"c\": \"1\"\n  }")
        #expect(ResultExport.xlsxRow(["0", "2.5000"], columns: columns) == "<row><c t=\"b\"><v>0</v></c><c><v>2.5000</v></c></row>")
    }

    /// A database with a limit of its own holds what is typed to it, and leaves what was chosen for the others.
    @Test @MainActor func anInsertHasNoMoreRowsThanTheDatabaseTakes() {
        let key = "ResultExportRowsPerStatement", before = UserDefaults.standard.object(forKey: "ResultExportRowsPerStatement")
        defer { UserDefaults.standard.set(before, forKey: key) }
        func model(_ driver: any DatabaseDriver) -> ExportWizardModel {
            ExportWizardModel(
                query: QueryText.exportQuery("select 1", dialect: driver.dialect), source: "", name: "a", driver: driver, insertTable: "t",
                connect: { throw CancellationError() })
        }
        UserDefaults.standard.set(5000, forKey: key)
        #expect(model(PostgresDriver()).rowsPerStatement == 5000)
        let limited = model(SQLServerDriver())
        #expect(limited.rowsPerStatement == 1000)
        limited.rowsPerStatementText = "4000"
        limited.settleRowsPerStatement()
        #expect(limited.rowsPerStatementText == "1000" && UserDefaults.standard.integer(forKey: key) == 5000)
        limited.rowsPerStatementText = "20"
        limited.settleRowsPerStatement()
        #expect(UserDefaults.standard.integer(forKey: key) == 20)
    }

    @Test func writesInsertsOfSoManyRowsQuotedForTheDriver() throws {
        let columns: [QueryResult.Column] = [.init(name: "id", typeName: "integer"), .init(name: "Note", typeName: "text")]
        // A statement goes on over the batches the rows come in.
        #expect(try inserts(columns, [[["1", "a"], ["2", nil]], [["3", "it's"], ["4", "1"]]], rows: 3) == """
            BEFORE;

            INSERT INTO t (id, "Note") VALUES
            (1, 'a'),
            (2, NULL),
            (3, 'it''s');

            INSERT INTO t (id, "Note") VALUES
            (4, '1');

            AFTER;

            """)
        #expect(try inserts(columns, [[]], rows: 3) == "BEFORE;\n\nAFTER;\n")
        // Large rows end a statement early.
        let large = String(repeating: "x", count: 700_000)
        #expect(try inserts(columns, [[["1", large], ["2", large]]], rows: 100).components(separatedBy: "INSERT").count == 3)
        let bytes: [QueryResult.Column] = [.init(name: "Id", typeName: "blob"), .init(name: "b", typeName: "varchar")]
        let text = try inserts(bytes, [[["0x", "0x41"], ["0xFF", #"a\'"#]]], rows: 5, driver: MySQLDriver())
        #expect(text.contains("INSERT INTO t (`Id`, b) VALUES\n('', '0x41'),\n(0xFF, 'a\\\\''');"))
        #expect(throws: ExportFailure.self) { try self.inserts([columns[0], columns[0]], [[["1", "2"]]], rows: 5) }
    }

    @Test func aFileForSQLServerHasBatchesAndSetsIdentities() throws {
        let columns: [QueryResult.Column] = [.init(name: "id", typeName: "int", isIdentity: true), .init(name: "v", typeName: "int")]
        let some = try inserts(columns, [[["1", "2"], ["3", "4"]]], rows: 1, driver: SQLServerDriver())
        let set = "IF COLUMNPROPERTY(OBJECT_ID(N't'), N'id', 'IsIdentity') = 1 SET IDENTITY_INSERT t"
        #expect(some == "BEFORE;\n\n\(set) ON;\n\nINSERT INTO t (id, v) VALUES\n(1, 2);\n\nINSERT INTO t (id, v) VALUES\n(3, 4);\n\n\(set) OFF;\n\nAFTER;\n")
        let rows = (0..<2500).map { ["\($0)", "1"] as [String?] }
        let many = try inserts(columns, [rows], rows: 300, driver: SQLServerDriver())
        #expect(many.components(separatedBy: ";\nGO\n\nINSERT INTO").count == 3)
        #expect(many.components(separatedBy: "IDENTITY_INSERT").count == 3)
        // The first is begun by what is before the rows.
        let guarded = try inserts(columns, [rows], rows: 300, driver: SQLServerDriver(), insertGuard: "START;\n")
        #expect(
            guarded == many.replacingOccurrences(of: ";\nGO\n\nINSERT INTO", with: ";\nGO\nSTART;\n\nINSERT INTO")
                .replacingOccurrences(of: ");\n\nINSERT INTO", with: ");\nSTART;\n\nINSERT INTO"))
        #expect(guarded.components(separatedBy: "START;").count == guarded.components(separatedBy: "INSERT INTO").count - 1)
        // Without rows, or for the others, there is nothing of this.
        #expect(try inserts(columns, [[]], rows: 5, driver: SQLServerDriver()) == "BEFORE;\n\nAFTER;\n")
        #expect(try !inserts(columns, [rows], rows: 300).contains("GO\n"))
        let plain = columns.map { QueryResult.Column(name: $0.name, typeName: $0.typeName) }
        #expect(try !inserts(plain, [[["1", "2"]]], rows: 5, driver: SQLServerDriver()).contains("IDENTITY"))
    }

    @Test func checksumsLikeZip() {
        var crc = CRC32()
        crc.update(Data("123456789".utf8))
        #expect(crc.value == 0xCBF4_3926)
    }

    @Test func findsTheLimitAndOffsetTheQueryEndsIn() {
        let dialect = SQLDialect.postgres
        let query = QueryText.exportQuery("select * from t\nwhere a = 'limit 5'\nLIMIT 100 offset 20 ; -- done\n", dialect: dialect)
        #expect(query.sql == "select * from t\nwhere a = 'limit 5'\nLIMIT 100 offset 20")
        #expect(query.withoutLimit == "select * from t\nwhere a = 'limit 5'")
        #expect(query.limitClause == "LIMIT 100 offset 20")
        #expect(!query.hasSeveralStatements)

        #expect(QueryText.exportQuery("select * from t offset 5", dialect: dialect).limitClause == "offset 5")
        #expect(QueryText.exportQuery("select * from (select 1 limit 5) s", dialect: dialect).limitClause == nil)
        #expect(QueryText.exportQuery("select 1 -- limit 5", dialect: dialect).limitClause == nil)
        #expect(QueryText.exportQuery("select 1 as climit", dialect: dialect).limitClause == nil)
        #expect(QueryText.exportQuery("select 1; select 2;", dialect: dialect).hasSeveralStatements)
        #expect(!QueryText.exportQuery("select ';' as semi;", dialect: dialect).hasSeveralStatements)
    }

    @Test func aSemicolonBeforeTheQueryEndsNothing() {
        for sql in [";with a as (select 1 x) select * from a", " ;\n; with a as (select 1 x) select * from a;", "-- a\n;with a as (select 1 x) select * from a"] {
            let query = QueryText.exportQuery(sql, dialect: .sqlServer)
            #expect(query.sql == "with a as (select 1 x) select * from a" && !query.hasSeveralStatements, "\(sql)")
        }
        #expect(QueryText.exportQuery(";select 1; select 2", dialect: .sqlServer).hasSeveralStatements)
        #expect(QueryText.exportQuery("/*+ a */ select 1", dialect: .mysql).sql == "/*+ a */ select 1")
        #expect(QueryText.exportQuery(";select 1 limit 5", dialect: .postgres).withoutLimit == "select 1")
        #expect(QueryText.exportQuery(" ; ", dialect: .sqlServer).sql.isEmpty)
    }

    @Test func anInsertLeavesOutWhatTheServerFillsIn() throws {
        let columns: [QueryResult.Column] = [.init(name: "id", typeName: "int"), .init(name: "r", typeName: "rowversion", refusesValues: true)]
        #expect(try inserts(columns, [[["1", "0x01"]]], rows: 5, driver: SQLServerDriver()).contains("INSERT INTO t (id) VALUES\n(1);"))
        #expect(throws: ExportFailure.self) { try self.inserts([columns[1]], [[["0x01"]]], rows: 5, driver: SQLServerDriver()) }
        // What is known of the table itself comes first.
        var style = InsertStyle(table: "t", driver: SQLServerDriver())
        style.refused = ["id"]
        #expect(style.head(columns) == "INSERT INTO t (r) VALUES\n" && style.values(["1", "0x01"], columns: columns) == "(0x01)")
    }

    /// What the server wrote as SQL is not put in quotes again.
    @Test func aValueWrittenByTheServerStaysAsItIs() {
        let columns: [QueryResult.Column] = [.init(name: "v", typeName: "nvarchar(max)"), .init(name: "n", typeName: "nvarchar(9)")]
        var style = InsertStyle(table: "t", driver: SQLServerDriver())
        style.written = ["v"]
        #expect(style.values(["CAST(1 AS int)", "a"], columns: columns) == "(CAST(1 AS int), N'a')")
        #expect(style.values([nil, nil], columns: columns) == "(NULL, NULL)")
    }

    @Test func aNameOrAStringAtTheEndIsAPartOfTheQuery() {
        for (dialect, sql) in [
            (SQLDialect.sqlServer, "select * from [dbo].[Orders]"), (.sqlServer, "select * from t where region = 'EU'"),
            (.postgres, #"select * from "Orders""#), (.mysql, "select * from `Orders`"), (.postgres, "select * from t where a = 'x;'"),
        ] {
            for end in ["", ";", " ; -- done", "\n/* a */\n"] {
                let query = QueryText.exportQuery(sql + end, dialect: dialect)
                #expect(query.sql == sql && query.withoutLimit == sql && !query.hasSeveralStatements, "\(sql + end)")
            }
        }
        for end in ["\nGO", ";\ngo\n", "\nGO -- a\nGO"] { #expect(QueryText.exportQuery("select 1" + end, dialect: .sqlServer).sql == "select 1") }
        #expect(QueryText.exportQuery("select 1\ngo", dialect: .postgres).sql == "select 1\ngo")
    }

    @Test func theTableIsTheLastOfTheNamesWritten() {
        func table(_ from: String, _ dialect: SQLDialect = .sqlServer) -> [String?]? {
            QueryText.firstTable(in: "select * from " + from + " where a = 1", dialect: dialect).map { [$0.schema, $0.table] }
        }
        #expect(table("orders") == [nil, "orders"] && table("dbo.orders o") == ["dbo", "orders"])
        #expect(table("shop.dbo.orders") == ["dbo", "orders"] && table("[a.b] . [Shop].[dbo].[Or]]ders]") == ["dbo", "Or]ders"])
        #expect(table("shop..orders") == [nil, "orders"] && table("srv.shop..orders, u") == [nil, "orders"])
        // SQL Server and MySQL keep a name without quotes as it is written.
        #expect(table("dbo.OrderLines") == ["dbo", "OrderLines"] && table("OrderLines", .mysql) == [nil, "OrderLines"])
        #expect(table("Public.OrderLines", .postgres) == ["public", "orderlines"])
        #expect(table("shop.public.orders", .postgres) == ["public", "orders"] && table("`shop`.`t`", .mysql) == ["shop", "t"])
    }

    @Test func namesTheFileDatabaseSchemaTable() {
        let dialect = SQLDialect.postgres
        func name(_ sql: String, database: String? = "shop", schema: String? = "public") -> String {
            QueryText.exportFileName(database: database, schema: schema, sql: sql, dialect: dialect)
        }
        #expect(name("select * from customers limit 100;") == "shop-public-customers")
        #expect(name("select * from Sales.Orders o join x on true") == "shop-sales-orders")
        #expect(name(#"select * from "My Schema"."Odd ""T"" 2""#) == "shop-My-Schema-Odd-T-2")
        #expect(name("select 'from nowhere' -- from comments\nfrom real_one") == "shop-public-real_one")
        #expect(name("select 1", schema: nil) == "shop-results")
        #expect(name("select 1", database: nil, schema: nil) == "results")
        #expect(name("select * from café") == "shop-public-caf")
    }

    @Test func laysOutJSONInItsOwnOrder() {
        #expect(QueryText.prettyJSON(#"{"z":[1,{"s":"a,{b}\"c"}],"e":{},"l":[]}"#) == """
            {
              "z": [
                1,
                {
                  "s": "a,{b}\\"c"
                }
              ],
              "e": {},
              "l": []
            }
            """)
        #expect(QueryText.prettyJSON("not { json") == "not { json")
    }
}
