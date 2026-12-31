import AppKit
import DatabaseDriver
import MySQLDriver
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

private func table(_ name: String, _ columns: [String], kind: String = "table") -> CatalogNode {
    CatalogNode(name: name, kind: kind, children: columns.map { CatalogNode(name: $0, kind: "column", detail: "text") })
}

private let shop = [
    CatalogNode(name: "pg_catalog", kind: "schema", children: [table("pg_class", ["relname"])]),
    CatalogNode(name: "public", kind: "schema", children: [
        table("orders", ["id", "customer_id", "placed_at"]),
        table("customers", ["id", "email"]),
        table("Odd Name", ["Mixed", "plain"]),
        table("order_totals", ["total"], kind: "view"),
        CatalogNode(name: "orders_of", kind: "function", detail: "integer", signature: "customer integer"),
        CatalogNode(name: "touch", kind: "function", detail: "trigger", signature: ""),
        CatalogNode(name: "tidy", kind: "procedure", signature: ""),
    ]),
    CatalogNode(name: "sales", kind: "schema", children: [
        table("leads", ["id", "score"]), CatalogNode(name: "won", kind: "function", detail: "bigint", signature: ""),
    ]),
]

private func names(schema: String? = "public") -> SQLCompletion.Names {
    .init(catalog: shop, schema: schema, database: "app", isSystemSchema: { $0 == "pg_catalog" })
}

/// Completes at the `|`.
private func complete(
    _ marked: String, _ dialect: SQLDialect = .postgres, names given: SQLCompletion.Names = names(), isAsked: Bool = false
) -> SQLCompletion? {
    let cursor = (marked as NSString).range(of: "|").location
    return SQLCompletion.at(
        cursor, in: marked.replacingOccurrences(of: "|", with: ""), dialect: dialect, names: given, isAsked: isAsked)
}

private func texts(
    _ marked: String, _ dialect: SQLDialect = .postgres, names given: SQLCompletion.Names = names(), isAsked: Bool = false
) -> [String] {
    complete(marked, dialect, names: given, isAsked: isAsked)?.items.map(\.text) ?? []
}

@Suite struct SQLCompletionTests {
    @Test func onlyTheWordsOfOneStatementAreGiven() {
        func words(_ sql: String, _ statements: SQLWords.Statements) -> [String]? {
            SQLWords.words(in: Array(sql.utf16), dialect: .postgres, of: statements)?.map {
                (sql as NSString).substring(with: $0.range)
            }
        }
        let sql = "a \"b;\" ';' /* ; */; c; d -- ;\n e"
        #expect(words(sql, .all) == ["a", "\"b;\"", "';'", ";", "c", ";", "d", "e"])
        #expect(words(sql, .first) == ["a", "\"b;\"", "';'"])
        #expect(words(sql, .last) == [";", "d", "e"])
        #expect(words("a", .first) == ["a"] && words("a", .last) == ["a"])
        #expect(words("a; b -- c", .first) == nil && words("a; b -- c", .last) == nil)
    }

    /// The Connections panel leaves them out, but they are called by hand.
    @Test func anExtensionsFunctionsAreOffered() {
        let crypt = CatalogNode(
            name: "crypt", kind: "function", detail: "text", signature: "text, text", isFromExtension: true)
        let names = SQLCompletion.Names(
            catalog: [CatalogNode(name: "public", kind: "schema", children: [crypt])], schema: "public")
        #expect(texts("select cryp|", names: names).contains { $0.hasPrefix("crypt") })
    }

    @Test(arguments: [
        "insert into or|", "update or|", "delete from or|", "drop table or|",
    ])
    func tablesComeWhereATableGoes(_ sql: String) {
        #expect(texts(sql) == ["orders", "order_totals"])
    }

    @Test(arguments: [
        "select * from or|", "select * from customers c join or|", "select * from customers, or|",
        "select 1; select * from or|", "select * from customers c join orders o on c.id = o.id, or|",
        "delete from customers using or|",
    ])
    func functionsComeAfterTheTablesAQueryReads(_ sql: String) {
        #expect(texts(sql) == ["orders", "order_totals", "orders_of()"])
        // MySQL selects from no function.
        #expect(texts(sql, .mysql) == ["orders", "order_totals"])
    }

    @Test(arguments: ["CREATE FUNCTION public.f(a integer)\nRETURNS integer\nLANGUAGE plpgsql\nAS $$\n", "CREATE PROCEDURE f() AS $f$ "])
    func theBodyOfARoutineIsCompletedAsAQueryIs(_ header: String) {
        #expect(texts(header + "BEGIN\n    SELECT * FROM or|") == texts("select * from or|"))
        #expect(texts(header + "BEGIN\n    SELECT * FROM or|;\nEND;\n$$;") == texts("select * from or|"))
        #expect(texts(header + "DECLARE n int;\nBEGIN\n    n := 1;\n    UPDATE customers c SET email = 'x' WHERE c.|").contains("email"))
        #expect(texts(header + "BEGIN\n    PERFORM 1;\n    SELECT o.pla| FROM orders o;\nEND;\n$$;") == ["placed_at"])
    }

    @Test func aMySQLBodyIsCompletedAsAQueryIs() {
        let header = "CREATE FUNCTION f(a INT)\nRETURNS INT\nDETERMINISTIC\nBEGIN\n    "
        #expect(texts(header + "SELECT * FROM or|", .mysql) == texts("select * from or|", .mysql))
        #expect(texts(header + "SELECT o.pla| FROM orders o;\nEND", .mysql) == ["placed_at"])
    }

    /// With what an editor of a routine or a trigger knows.
    private func inEditor(_ marked: String, _ driver: any DatabaseDriver = PostgresDriver(), isAsked: Bool = false) -> [SQLCompletion.Item] {
        var known = names()
        known.routineSyntax = driver.capabilities.routineSyntax
        known.triggerColumns = [CatalogNode(name: "state", kind: "column", detail: "text"), CatalogNode(name: "Big One", kind: "column")]
        return complete(marked, driver.dialect, names: known, isAsked: isAsked)?.items ?? []
    }
    private func locals(_ marked: String, _ driver: any DatabaseDriver = PostgresDriver()) -> [String] {
        inEditor(marked, driver, isAsked: true).compactMap { item in
            guard case .object(let node) = item.kind, ["argument", "variable"].contains(node.kind) else { return nil }
            return [item.text, item.detail].compactMap { $0 }.joined(separator: " ")
        }
    }

    @Test func aBodyIsOfferedItsArguments() {
        let header = "CREATE FUNCTION public.f(zCustomer uuid, OUT \"zBig One\" numeric(10, 2), integer, VARIADIC zrest text[] DEFAULT '{}')\n"
            + "RETURNS integer LANGUAGE plpgsql AS $$\n"
        let all = ["zCustomer uuid", "\"zBig One\" numeric(10, 2)", "zrest text[]"]
        // Closed or still to be.
        #expect(locals(header + "BEGIN\n    RETURN z|") == all)
        #expect(locals(header + "BEGIN\n    RETURN z|;\nEND;\n$$;") == all)
        #expect(locals(header + "BEGIN\n    PERFORM 1;\n    IF z| THEN\nEND;\n$$;") == all)
        #expect(locals(header + "BEGIN\n    LOOP\n    z|\nEND;\n$$;") == all)
        #expect(locals(header + "BEGIN\n    PERFORM 1;\n    z| := 1;\nEND;\n$$;") == all)
        #expect(locals(header + "BEGIN\n    SELECT id FROM orders WHERE customer_id = z|;\nEND;\n$$;") == all)
        #expect(inEditor(header + "BEGIN RETURN \"zB|\"; END; $$").map(\.text) == ["\"zBig One\""])
        // Renamed, it goes by its new name.
        #expect(locals("CREATE FUNCTION f(renamed integer) RETURNS int AS $$ BEGIN RETURN ren| END $$") == ["renamed integer"])
        // Not outside of the body, nor where a table or a column of one goes.
        #expect(locals("CREATE FUNCTION f(zone integer DEFAULT z|) RETURNS integer AS $$ $$").isEmpty)
        #expect(locals(header + "BEGIN END; $$ LANGUAGE z|").isEmpty)
        #expect(locals(header + "BEGIN SELECT * FROM z|").isEmpty && locals(header + "BEGIN SELECT o.| FROM orders o").isEmpty)
        #expect(locals(header + "BEGIN INSERT INTO z|").isEmpty)
        // A query tab reads none.
        #expect(!texts(header + "BEGIN RETURN zre|").contains("zrest"))
    }

    @Test func theColumnsOfAReturnedTableAreArgumentsToo() {
        let header = "CREATE FUNCTION f(za int) RETURNS TABLE (zb numeric(4, 1), zc text) LANGUAGE plpgsql AS $$ "
        #expect(locals(header + "BEGIN zc := z| END $$") == ["za int", "zb numeric(4, 1)", "zc text"])
    }

    @Test func whatADeclareSectionDeclaresIsOffered() {
        let header = "CREATE FUNCTION f(za int) RETURNS int LANGUAGE plpgsql AS $$\n<<top>>\nDECLARE\n"
            + "    zn CONSTANT integer NOT NULL := 1; -- z\n    zrow orders%ROWTYPE;\n    zc NO SCROLL CURSOR FOR SELECT 1;\n"
            + "    zt timestamp\n        with time zone = now();\n"
        let all = ["za int", "zn integer", "zrow orders%ROWTYPE", "zc cursor", "zt timestamp with time zone"]
        #expect(locals(header + "BEGIN\n    RETURN z|;\nEND;\n$$") == all)
        #expect(locals(header + "    zlast int := z|;\nBEGIN\nEND;\n$$") == all)
        #expect(locals(header + "BEGIN\n    SELECT 1 INTO z| FROM orders;\nEND;\n$$") == all)
        #expect(locals(header + "BEGIN\n    SELECT 1, 2 INTO zn, z|;\nEND;\n$$") == all)
        // An inner block has the outer one's, and keeps its own.
        let inner = header + "BEGIN\n    IF true THEN zn := CASE WHEN true THEN 1 END; END IF;\n    DECLARE zn text; zin int; BEGIN "
        #expect(locals(inner + "z| END;\nEND;\n$$") == all.filter { $0 != "zn integer" } + ["zn text", "zin int"])
        #expect(locals(inner + "NULL; END;\n    RETURN z|;\nEND;\n$$") == all)
    }

    @Test func aMySQLBodyIsOfferedItsArgumentsAndVariables() {
        let header = "CREATE PROCEDURE `f`(IN za INT, OUT `z b` ENUM('x', 'y'))\nBEGIN\n"
            + "    DECLARE zn, zm INT UNSIGNED DEFAULT 0;\n    DECLARE zgone CONDITION FOR SQLSTATE '42S02';\n"
            + "    DECLARE zc CURSOR FOR SELECT 1;\n    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN DECLARE zin INT; ROLLBACK; END;\n"
        let all = ["za INT", "`z b` ENUM('x', 'y')", "zn INT UNSIGNED", "zm INT UNSIGNED", "zc cursor"]
        #expect(locals(header + "    SET z| = 1;\nEND", MySQLDriver()) == all)
        #expect(locals(header + "    FETCH zc INTO z|;\nEND", MySQLDriver()) == all)
        #expect(locals(header + "    INSERT IGNORE INTO z|;\nEND", MySQLDriver()).isEmpty)
        let trigger = "CREATE TRIGGER t BEFORE INSERT ON orders FOR EACH ROW\nBEGIN\n    DECLARE zn INT;\n    "
        #expect(locals(trigger + "SET z|;\nEND", MySQLDriver()) == ["zn INT"])
    }

    @Test func aTriggerIsCompletedWithItsTableAndFunctions() {
        let start = "CREATE OR REPLACE TRIGGER t BEFORE INSERT OR UPDATE OF id ON "
        #expect(inEditor(start + "or|").map(\.text) == ["orders", "order_totals"])
        #expect(inEditor(start + "sales.|").map(\.text) == ["leads"])
        let row = start + "orders FOR EACH ROW "
        #expect(inEditor(row + "EXECUTE FUNCTION |", isAsked: true).map(\.text) == ["touch()"])
        #expect(inEditor(row + "EXECUTE FUNCTION public.|").map(\.text) == ["touch()"])
        #expect(inEditor(row + "EXECUTE FUNCTION to|()").map(\.text) == ["touch"])
        for name in ["NEW", "old"] {
            #expect(inEditor(row + "WHEN (\(name).|").map(\.text) == ["state", "\"Big One\""])
            #expect(inEditor("CREATE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN \(name).st| := 1; END $$").map(\.text) == ["state"])
        }
        #expect(inEditor("CREATE TRIGGER t BEFORE INSERT ON orders FOR EACH ROW SET NEW.|", MySQLDriver()).first?.text == "state")
        // A function that returns a trigger names no table of one.
        #expect(!inEditor("CREATE FUNCTION f() RETURNS trigger AS $$ BEGIN SELECT * FROM orders o JOIN customers c ON or|").contains { $0.text == "order_totals" })
        #expect(texts("select new.|").isEmpty)
    }

    @Test func aFunctionReadAsATableIsACall() {
        #expect(complete("select * from orders_|")?.items.first?.caretFromEnd == 1)
        #expect(texts("select * from orders_|(1)") == ["orders_of"])
        #expect(texts("select * from public.orders_|") == ["orders_of()"])
        #expect(texts("select * from wo|") == ["sales.won()"])
        #expect(texts("delete from sales.|") == ["leads"])
        // The server's own that give rows, and no others.
        #expect(texts("select * from generate_se|") == ["generate_series()"])
        #expect(texts("select * from tou|") == [] && texts("select * from tid|") == [])
        #expect(texts("select * from orders_of(1) wh|").first == "where")
    }

    @Test func callIsOfferedInBothDialects() {
        #expect(texts("cal|") == ["call"] && texts("CAL|", .mysql) == ["CALL"])
        // Still a plain name where a name goes.
        #expect(SQLDialect.postgres.identifier("call") == "call")
    }

    /// T-SQL finds a function that gives a value only with its schema, and runs a procedure without parentheses.
    @Test func sqlServerCallsAreWrittenAsItTakesThem() {
        func routine(_ name: String, _ kind: String, _ detail: String?) -> CatalogNode {
            CatalogNode(name: name, kind: kind, detail: detail, signature: "@id int", parameters: [.init(name: "@id", type: "int")])
        }
        let nodes = [routine("ship", "procedure", nil), routine("ship_cost", "function", "int"), routine("ship_lines", "function", "table")]
        let known = SQLCompletion.Names(
            catalog: [CatalogNode(name: "dbo", kind: "schema", children: nodes)], schema: "dbo", isSystemSchema: { _ in false })
        #expect(texts("exec sh|", .sqlServer, names: known) == ["ship"])
        #expect(texts("execute dbo.sh|", .sqlServer, names: known) == ["ship"])
        #expect(texts("select * from ship|", .sqlServer, names: known) == ["ship_lines()"])
        #expect(texts("select 1 where ship|", .sqlServer, names: known) == ["dbo.ship_cost()"])
        #expect(texts("select 1 where dbo.ship|", .sqlServer, names: known) == ["ship_cost()"])
        for apply in ["cross", "outer"] { #expect(texts("select * from t \(apply) apply dbo.ship|", .sqlServer, names: known) == ["ship_lines()"]) }
        #expect(texts("drop function dbo.ship|", .sqlServer, names: known) == ["ship_cost()", "ship_lines()"])
    }

    @Test func aReservedWordIsQuotedAsANameButNotAsAFunction() {
        let names = SQLCompletion.Names(
            catalog: [
                CatalogNode(name: "public", kind: "schema", children: [table("logins", ["user", "verbose", "concurrently"])]),
            ], schema: "public", database: "app", isSystemSchema: { _ in false })
        #expect(texts("select use| from logins", names: names).first == "\"user\"")
        #expect(texts("select l.| from logins l", names: names) == ["\"user\"", "\"verbose\"", "\"concurrently\""])
        #expect(texts("select current_sch|") == ["current_schema()"])
    }

    @Test func tablesOfOtherSchemasBringTheirSchemaAndSchemasComeAfter() {
        #expect(texts("select * from lea|") == ["sales.leads"])
        #expect(texts("select * from sal|") == ["sales"])
        #expect(texts("select * from sales.|") == ["leads", "won()"])
        #expect(texts("select * from pg_c|") == ["pg_catalog"])
        #expect(texts("select * from pg_catalog.pg|") == ["pg_class"])
        // Where names land is not known: every one says its schema.
        #expect(texts("select * from orders|", names: names(schema: nil)) == ["public.orders", "public.orders_of()"])
        #expect(texts("select * from lea|", names: names(schema: "sales")) == ["leads"])
    }

    @Test func columnsComeAfterATablesNameOrAlias() {
        #expect(texts("select o.| from orders o") == ["id", "customer_id", "placed_at"])
        #expect(texts("select * from orders as o where o.pl|") == ["placed_at"])
        #expect(texts("select orders.c| from orders") == ["customer_id"])
        #expect(texts("select orders.c|") == ["customer_id"])
        #expect(texts("select sales.leads.s|") == ["score"])
        #expect(texts("select * from orders o join sales.leads l on l.|") == ["id", "score"])
        #expect(texts("select nothing.| from orders") == [])
    }

    @Test func columnsOfTheTablesNamedComeInExpressions() {
        #expect(texts("select pl| from orders").first == "placed_at")
        #expect(texts("select * from orders where cust|") == ["customer_id"])
        #expect(texts("select * from orders o join customers c on em|") == ["email"])
        #expect(texts("insert into orders (pl|").first == "placed_at")
        #expect(texts("update orders set pl|").first == "placed_at")
        #expect(texts("select * from orders order by pl|").first == "placed_at")
        // Both have it, so each says whose it is.
        #expect(texts("select * from orders o join customers c on id|") == ["o.id", "c.id", "identity", "customer_id"])
    }

    @Test func aQuerySeesItsOwnTablesAndThoseAroundIt() {
        #expect(texts("select sco| from orders where id in (select id from sales.leads)") == [])
        #expect(texts("select * from orders where id in (select sco| from sales.leads)") == ["score"])
        #expect(texts("select * from orders where exists (select 1 from sales.leads where plac|)") == ["placed_at"])
        #expect(texts("select placed_at from orders union select plac| from sales.leads") == [])
        #expect(texts("select * from orders; select plac|") == [])
    }

    @Test func fromIsNotAlwaysAboutTables() {
        #expect(texts("select * from orders where extract(year from plac|") == ["placed_at"])
        #expect(texts("select * from orders where id is distinct from cust|") == ["customer_id"])
        #expect(texts("select * from orders for update sk|") == ["skip"])
    }

    @Test func keywordsFollowTheCaseTyped() {
        #expect(texts("sel|") == ["select"])
        #expect(texts("SEL|") == ["SELECT"])
        #expect(texts("s|").first == "select")
        #expect(texts("select * f|").first == "from")
        #expect(texts("select * from orders wh|") == ["where", "when"])
    }

    @Test func functionsComeWhereAValueGoes() {
        #expect(texts("select cou|") == ["count()"])
        #expect(texts("select COU|") == ["COUNT()"])
        #expect(texts("select count|").first == "count()")
        #expect(complete("select count|")?.items.first?.caretFromEnd == 1)
        #expect(complete("select now|")?.items.first?.caretFromEnd == 0)
        #expect(texts("select cou|(id) from orders") == ["count"])
        // Below columns, above keywords.
        #expect(texts("select c| from orders").first == "customer_id")
        let all = texts("select c|")
        #expect(all.firstIndex(of: "count()")! < all.firstIndex(of: "collate")!)
        // Once, not as a keyword too.
        #expect(texts("select left|") == ["left()"])
        #expect(texts("select * from orders lef|") == ["left"])
        #expect(texts("select * from coun|") == [])
        #expect(texts("coun|") == [])
        #expect(texts("select group_c|", .mysql) == ["group_concat()"])
    }

    @Test(arguments: ["select ord|", "select ord| from customers", "select id, ord|", "select count(ord|", "select distinct ord|"])
    func tablesAndViewsComeBetweenSelectAndFrom(_ sql: String) {
        #expect(texts(sql) == ["orders", "order_totals", "orders_of()", "order"])
    }

    @Test func tablesInTheSelectListAreWrittenAsAfterFrom() {
        #expect(texts("select lea|") == ["sales.leads", "lead()", "least()", "leakproof"])
        #expect(texts("select lea|", names: names(schema: "sales")).first == "leads")
        #expect(texts("select ord|", names: names(schema: nil)).prefix(2) == ["public.orders", "public.order_totals"])
        #expect(texts("select \"Od|") == ["\"Odd Name\""])
        // No schemas of their own, nor the server's tables.
        let system = texts("select pg_c|")
        #expect(texts("select sal|") == [] && !system.contains("pg_catalog") && !system.contains { $0.hasSuffix("pg_class") })
        let flat = SQLCompletion.Names(catalog: shop[1].children, hasSchemas: false, database: "app")
        #expect(texts("select ord|", .mysql, names: flat) == ["ord()", "orders", "order_totals", "orders_of()", "order"])
    }

    @Test func tablesInTheSelectListComeBelowWhatTheQueryNames() {
        // Its own columns and tables first, and `customers` once.
        #expect(texts("select cust| from orders, customers") == ["customer_id", "customers"])
        #expect(texts("select o| from customers").prefix(3) == ["orders", "\"Odd Name\"", "order_totals"])
        let all = texts("select | from customers c", isAsked: true)
        #expect(all.prefix(4) == ["id", "email", "c", "orders"])
        #expect(!all.contains("customers"))
        // The same name elsewhere is another table.
        let twin = names(schema: "public")
        var catalog = twin.catalog
        catalog[2].children.append(table("orders", ["id"]))
        let twins = SQLCompletion.Names(catalog: catalog, schema: "public", database: "app", isSystemSchema: { $0 == "pg_catalog" })
        #expect(texts("select ord| from orders", names: twins) == ["orders", "order_totals", "sales.orders", "orders_of()", "order"])
        let flat = SQLCompletion.Names(catalog: shop[1].children, hasSchemas: false, database: "app")
        #expect(texts("select ord| from orders", .mysql, names: flat) == ["ord()", "orders", "order_totals", "orders_of()", "order"])
    }

    @Test func tablesStayOutOfWhatFollowsTheSelectList() {
        #expect(texts("select * from orders where cust|") == ["customer_id"])
        #expect(texts("select * from orders order by cust|") == ["customer_id"])
        #expect(texts("select 1 into cust|") == ["customers"])
        #expect(texts("update orders set cust|") == ["customer_id"])
        #expect(texts("select * from orders where id in (select cust|") == ["customer_id", "customers"])
        #expect(texts("select 1 union select cust|") == ["customers"])
    }

    @Test func theUsersOwnFunctionsAreOfferedWithTheirArguments() {
        let own = complete("select orders_|")?.items.first
        #expect(own?.text == "orders_of()" && own?.caretFromEnd == 1 && own?.detail == "(customer integer) → integer")
        #expect(complete("select sales.w|")?.items.map(\.text) == ["won()"])
        #expect(texts("select wo|") == ["sales.won()"])
        // One that is written with its schema says which.
        #expect(complete("select wo|")?.items.first?.detail == "sales · () → bigint")
        #expect(complete("select * from wo|")?.items.first?.detail == "sales · () → bigint")
        #expect(complete("select sales.w|")?.items.first?.detail == "() → bigint")
        // Only a trigger calls it.
        #expect(!texts("select tou|").contains("touch()"))
        #expect(texts("call ti|") == ["tidy()"])
        #expect(texts("call public.|") == ["tidy()"])
        #expect(!texts("select tid|").contains("tidy()"))
    }

    @Test func aNameOfTheUsersOwnIsLeftAlone() {
        #expect(complete("select * from orders o|") == nil)
        #expect(complete("select id as na|") == nil)
        #expect(complete("select count(*) n|") == nil)
    }

    /// `end` is a keyword of PostgreSQL's, and one that MySQL does not reserve.
    @Test func onlyKeywordsComeAfterTheEndOfACase() {
        var mysql = SQLDialect.mysql
        mysql.unreservedKeywords.insert("end")
        for dialect in [SQLDialect.postgres, mysql] {
            for sql in [
                "select case when a then 1 end fr|", "select case when a then case b when 1 then 2 end end fr|",
                "select case when t.end then 1 end fr|", "create view v as select case when a then 1 end fr|",
            ] {
                let items = complete(sql, dialect)?.items ?? []
                #expect(items.first?.text == "from", "\(sql)")
                #expect(items.allSatisfy { $0.kind == .keyword }, "\(sql)")
            }
            // An alias may be meant.
            #expect(complete("select case when a then 1 end f|", dialect) == nil)
            // Still inside of the outer one, where a value goes.
            #expect(texts("select case when a then 1 else cou|", dialect).contains("count()"))
        }
        let body = "CREATE FUNCTION f() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n    "
        let items = inEditor(body + "SELECT CASE WHEN a THEN 1 END fr|")
        #expect(items.first?.text == "from" && items.allSatisfy { $0.kind == .keyword })
    }

    @Test func theEndOfABlockIsNotThatOfACase() {
        var mysql = SQLDialect.mysql
        mysql.unreservedKeywords.insert("end")
        for dialect in [SQLDialect.postgres, mysql] {
            var known = names()
            known.routineSyntax = (dialect == .postgres ? PostgresDriver() as any DatabaseDriver : MySQLDriver()).capabilities.routineSyntax
            let header = dialect == .postgres
                ? "CREATE FUNCTION f() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n    " : "CREATE FUNCTION f() RETURNS INT\nBEGIN\n    "
            for block in [
                "IF a THEN SELECT 1; END", "IF a THEN SELECT 1; END IF", "LOOP SELECT 1; END LOOP",
                "CASE a WHEN 1 THEN SELECT 1; END", "CASE a WHEN 1 THEN BEGIN END",
            ] {
                #expect(texts(header + block + " cou|", dialect, names: known).contains("count()"), "\(block)")
            }
        }
    }

    @Test func typesComeWhereATypeGoes() {
        #expect(texts("select id::uu|") == ["uuid"])
        #expect(texts("select cast(id as uu|") == ["uuid"])
        #expect(texts("create table t (id uu|") == ["uuid"])
    }

    @Test func nothingComesInStringsCommentsNumbersAndParameters() {
        for sql in ["select 'sel|", "select 'sel|'", "-- sel|", "/* sel|", "select 1|", "select $1|", "select :sel|", "select @sel|"] {
            #expect(complete(sql) == nil, "\(sql)")
        }
        #expect(complete("sel|ect") == nil)
        #expect(complete("select |") == nil)
        #expect(complete("select |", isAsked: true) != nil)
        #expect(complete("|", isAsked: true)?.items.first?.text == "select")
    }

    @Test func quotedNamesStayQuoted() {
        #expect(texts("select * from od|") == ["\"Odd Name\""])
        #expect(texts("select * from \"Od|") == ["\"Odd Name\""])
        #expect(texts("select * from \"or|") == ["\"orders\"", "\"order_totals\"", "\"orders_of\"()"])
        #expect(texts("select \"Odd Name\".| from \"Odd Name\"") == ["\"Mixed\"", "plain"])
        // The rest of the text is not taken into the open name, and a closing quote is.
        #expect(texts("select \"pl| from \"orders\"") == ["\"placed_at\""])
        #expect(complete("select * from \"Od|\"")?.range == NSRange(location: 14, length: 4))
        #expect(complete("select * from \"Odd Name\"|") == nil)
    }

    @Test func aDatabaseWithoutSchemasOffersItsTables() {
        let flat = SQLCompletion.Names(catalog: shop[1].children, hasSchemas: false, database: "app")
        #expect(texts("select * from cu|", .mysql, names: flat) == ["customers"])
        #expect(texts("select * from app.cu|", .mysql, names: flat) == ["customers"])
        #expect(texts("select * from other.cu|", .mysql, names: flat) == [])
        #expect(texts("select * from `Od|", .mysql, names: flat) == ["`Odd Name`"])
        #expect(texts("select o.pl| from orders o", .mysql, names: flat) == ["placed_at"])
        #expect(texts("select o.pl| from other.orders o", .mysql, names: flat) == [])
    }

    @Test func withoutACatalogThereAreStillKeywords() {
        #expect(texts("sel|", names: .init()) == ["select"])
        #expect(complete("select * from or|", names: .init()) == nil)
    }

    @Test func rangesCountAsTheEditorDoes() {
        #expect(complete("select '😀', cu| from orders")?.range == NSRange(location: 13, length: 2))
    }

    @Test func theCodeOfAFunctionIsCompleted() {
        #expect(texts("create function f() returns void as $$ begin select * from cu|") == ["customers"])
    }

    @Test func aLongScriptAndALargeCatalogAreQuick() {
        let tables = (0..<3000).map { table("table_\($0)", (0..<20).map { "column_\($0)" }) }
        let names = SQLCompletion.Names(catalog: [CatalogNode(name: "public", kind: "schema", children: tables)], schema: "public")
        let sql = String(repeating: "select column_1 from table_1 where column_2 = 'x';\n", count: 400) + "select * from tab|"
        let clock = ContinuousClock()
        let elapsed = clock.measure { #expect(complete(sql, names: names)?.items.count == SQLCompletion.limit) }
        print("completion took \(elapsed)")
        #expect(elapsed < .seconds(2))
    }
}

nonisolated(unsafe) private let routines: SQLCompletion.Names = {
    func users(_ parameters: [RoutineParameter]) -> CatalogNode {
        CatalogNode(name: "get_users", kind: "function", detail: "SETOF users", signature: "x", parameters: parameters)
    }
    let customer = RoutineParameter(name: "_customer", type: "uuid")
    return .init(
        catalog: [
            CatalogNode(name: "public", kind: "schema", children: [
                users([customer]),
                users([
                    customer, RoutineParameter(name: "_limit", type: "integer", defaultValue: "50"),
                    RoutineParameter(name: "_offset", type: "integer", defaultValue: "0"),
                ]),
                CatalogNode(name: "tidy", kind: "procedure", signature: "x", parameters: [.init(name: "days", type: "integer")]),
            ]),
            CatalogNode(name: "identity", kind: "schema", children: [
                CatalogNode(
                    name: "join_all", kind: "function", detail: "text", signature: "x",
                    parameters: [.init(name: nil, type: "text"), .init(name: "parts", type: "text[]", isVariadic: true)])
            ]),
        ], schema: "public")
}()

@Suite struct SQLParameterHintTests {
    /// The hint at the `|`, as the current argument's name or type for each
    /// overload that fits.
    private func hint(_ marked: String, names: SQLCompletion.Names = routines, _ dialect: SQLDialect = .postgres) -> SQLParameterHint? {
        let cursor = (marked as NSString).range(of: "|").location
        return SQLParameterHint.at(cursor, in: marked.replacingOccurrences(of: "|", with: ""), dialect: dialect, names: names)
    }
    private func current(_ marked: String) -> [String] {
        (hint(marked)?.overloads ?? []).filter(\.fits).map { overload in
            guard let index = overload.current, let parameter = overload.routine.parameters?[index] else { return "-" }
            return parameter.name ?? parameter.type
        }
    }

    @Test func itFollowsTheArgumentBeingWritten() {
        #expect(current("select get_users(|") == ["_customer", "_customer"])
        #expect(current("select * from get_users('a,b', |") == ["_limit"])
        #expect(current("select get_users(x, 1, |)") == ["_offset"])
        #expect(current("select get_users('a|") == ["_customer", "_customer"])
        #expect(current("select get_users(x, 1, 2, 3|") == [])
        #expect(hint("select get_users(x, 1, 2, 3|")?.overloads.count == 2)
        // The one that fits comes first.
        #expect(hint("select get_users(x, |")?.overloads.map(\.fits) == [true, false])
        #expect(hint("select 1, get_users(|")?.open == 19)
    }

    @Test func namedArgumentsGoByTheirNames() {
        #expect(current("select get_users(x, _offset => |") == ["_offset"])
        #expect(current("select get_users(_offset => 1, _customer := |") == ["_customer"])
        #expect(current("select get_users(nothing => |") == [])
    }

    @Test func theInnermostKnownCallCounts() {
        #expect(current("select get_users(identity.join_all(|") == ["text"])
        #expect(current("select identity.join_all('a', 'b', 'c', |") == ["parts"])
        #expect(current("select get_users(lower(a, b|") == ["_customer", "_customer"])
        #expect(current("select get_users(array[1, 2, |") == ["_customer", "_customer"])
        #expect(current("select get_users((select a, b|") == ["_customer", "_customer"])
        #expect(current("select get_users(f(1, 2), |") == ["_limit"])
        #expect(current("select join_all(|") == ["text"])
        #expect(current("call tidy(|") == ["days"])
    }

    /// T-SQL runs a procedure without parentheses, and needs no semicolon after it.
    @Test func aProcedureCalledWithoutParenthesesHasOne() {
        let ship = CatalogNode(
            name: "ship", kind: "procedure", signature: "@id int, @note varchar(20)",
            parameters: [.init(name: "@id", type: "int"), .init(name: "@note", type: "varchar(20)")])
        let total = CatalogNode(name: "total", kind: "function", detail: "int", signature: "@id int", parameters: [.init(name: "@id", type: "int")])
        let names = SQLCompletion.Names(
            catalog: [CatalogNode(name: "dbo", kind: "schema", children: [ship, total])], schema: "dbo", isSystemSchema: { _ in false })
        func current(_ marked: String) -> String? { hint(marked, names: names, .sqlServer)?.current.parameter }
        #expect(current("exec ship |") == "@id int")
        #expect(current("select 1\nEXECUTE dbo.ship 1, |") == "@note varchar(20)")
        #expect(current("exec @result = [dbo].[ship] 1, 'a|") == "@note varchar(20)")
        #expect(current("exec ship @note = |") == "@note varchar(20)")
        #expect(current("exec ship @note = null, @id = |") == "@id int")
        #expect(current("exec ship null, @select|") == "@note varchar(20)")
        #expect(current("select dbo.total(|") == "@id int")
        for marked in ["exec |", "exec ship|", "exec ship 1; |", "exec ship 1\nselect |", "exec ship 1\ngo\n|", "exec ('ship') |", "exec total |", "ship |"] {
            #expect(hint(marked, names: names, .sqlServer) == nil, "\(marked)")
        }
    }

    @Test func outsideOfACallThereIsNone() {
        for sql in [
            "select get_users|", "select get_users(x)|", "select get_users(; select |", "create function get_users(|",
            "insert into get_users (|", "select (|", "select tidy(|", "select nobody.get_users(|", "select get_users( -- |",
        ] {
            #expect(hint(sql) == nil, "\(sql)")
        }
    }

    @Test func besideALineOnlyTheCurrentParameterAndItsPlaceAreGiven() {
        func current(_ marked: String) -> [String?] {
            let current = hint(marked)?.current
            return [current?.parameter, current?.place]
        }
        #expect(current("select get_users(x, 1,\n|") == ["_offset integer", "3 of 3"])
        // Two overloads fit, and give its place differently.
        #expect(current("select get_users(\n|") == ["_customer uuid", "1 of 1, +1 more"])
        #expect(current("select identity.join_all('a', 'b',\n|") == ["parts text[]…", "2 of 2"])
        #expect(current("select get_users(x, 1, 2,\n|") == [nil, "1 parameter"])
        #expect(current("select get_users(nothing =>\n|") == [nil, "1 parameter"])
        // Those that say the same are one.
        let node = CatalogNode(name: "f", kind: "function", signature: "x", parameters: [.init(name: "a", type: "text")])
        let twice = SQLParameterHint(open: 0, overloads: [
            .init(routine: node, current: 0, fits: true), .init(routine: node, current: 0, fits: true),
        ])
        #expect(twice.current.place == "1 of 1")
        let none = CatalogNode(name: "f", kind: "function", signature: "x", parameters: [])
        #expect(SQLParameterHint(open: 0, overloads: [.init(routine: none, current: nil, fits: true)]).current.place == "no parameters")
    }

    @Test func aParameterThatMayBeLeftOutIsInBracketsWithItsDefault() {
        func text(_ parameter: RoutineParameter) -> String { SQLParameterHint.text(parameter) }
        #expect(text(.init(name: "a", type: "uuid")) == "a uuid")
        #expect(text(.init(name: nil, type: "uuid")) == "uuid")
        #expect(text(.init(name: "a", type: "integer", defaultValue: "50")) == "[a integer = 50]")
        #expect(text(.init(name: "a", type: "integer", mode: "INOUT")) == "INOUT a integer")
        #expect(text(.init(name: "a", type: "text[]", isVariadic: true)) == "a text[]…")
        #expect(text(.init(name: "a", type: "text", defaultValue: String(repeating: "x", count: 30)))
            == "[a text = \(String(repeating: "x", count: 23))…]")
        let detail = complete("select get_us|", names: routines)?.items.last?.detail
        #expect(detail == "(_customer uuid, [_limit integer = 50], [_offset integer = 0]) → SETOF users")
    }
}

@MainActor
@Suite struct QueryEditorCompletionTests {
    private let sql = SQLEditing(CodeTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)))
    private var editor: CodeTextView { sql.editor }
    private let window = NSWindow(
        contentRect: NSRect(x: 100, y: 300, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)

    init() {
        window.isReleasedWhenClosed = false
        editor.isRichText = false
        editor.allowsUndo = true
        sql.names = { names() }
        sql.dialect = .postgres
        editor.colors = EditorColors(Appearance())
        window.contentView = editor
        window.makeFirstResponder(editor)
    }

    private func type(_ text: String) {
        for character in text { editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }
    private func press(_ selector: Selector) { editor.doCommand(by: selector) }
    /// A key press is an event of its own, and undo goes by events.
    private func nextEvent() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
    private var offered: [String] { editor.completions.completion?.items.map(\.text) ?? [] }

    @Test func returnAndTabAcceptWhatIsSelected() {
        type("select * from ord")
        #expect(offered == ["orders", "order_totals", "orders_of()"])
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "select * from order_totals")
        #expect(!editor.completions.isOpen)
        type(" where tot")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(editor.string == "select * from order_totals where total")
        #expect(editor.selectedRange() == NSRange(location: 38, length: 0))
    }

    @Test func acceptingAFunctionPutsTheCursorInItsParentheses() {
        type("select cou")
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "select count()")
        #expect(editor.selectedRange() == NSRange(location: 13, length: 0))
        #expect(!editor.completions.isOpen)
    }

    @Test func typingTheParenthesisThatWasFilledInStepsOverIt() {
        func accept(_ text: String) {
            type(text)
            press(#selector(NSResponder.insertTab(_:)))
        }
        accept("select cou")
        type(")")
        #expect(editor.string == "select count()")
        #expect(editor.selectedRange().location == 14)
        // Only once: the next is the user's own.
        type(")")
        #expect(editor.string == "select count())")

        // With something in it, one inside another, and text changed before it.
        editor.selectAll(nil)
        accept("select roun")
        accept("coales")
        type("a, 0)")
        #expect(editor.string == "select round(coalesce(a, 0))")
        editor.insertText("x, ", replacementRange: NSRange(location: 7, length: 0))
        editor.setSelectedRange(NSRange(location: 30, length: 0))
        type(")")
        #expect(editor.string == "select x, round(coalesce(a, 0))")
        #expect(editor.selectedRange().location == 31)
    }

    @Test func deletingAnOpeningParenthesisTakesTheOneFilledInAlong() {
        func accept(_ text: String) {
            type(text)
            press(#selector(NSResponder.insertTab(_:)))
        }
        accept("select roun")
        accept("coales")
        #expect(editor.string == "select round(coalesce())")
        nextEvent()
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "select round(coalesce)")
        editor.undoManager?.undo()
        #expect(editor.string == "select round(coalesce())")

        // With something between them, and the closing one stepped over.
        editor.selectAll(nil)
        accept("select roun")
        accept("coales")
        type("a, 0))")
        #expect(editor.string == "select round(coalesce(a, 0))")
        editor.setSelectedRange(NSRange(location: 13, length: 0))
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "select roundcoalesce(a, 0)")
        #expect(editor.selectedRange() == NSRange(location: 12, length: 0))
        // The one inside is still known, from the other side as well.
        editor.setSelectedRange(NSRange(location: 20, length: 0))
        press(#selector(NSResponder.deleteForward(_:)))
        #expect(editor.string == "select roundcoalescea, 0")
    }

    @Test func parenthesesTheUserWroteGoTogetherOnlyWhenEmpty() {
        type("select ()")
        editor.setSelectedRange(NSRange(location: 8, length: 0))
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "select ")
        // Put in whole: typed, the closing one would be the editor's.
        editor.string = "select (1)"
        editor.setSelectedRange(NSRange(location: 8, length: 0))
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "select 1)")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "select 1)")
    }

    /// The parentheses a completion wrote are no longer where the editor
    /// remembers them once the text is another.
    @Test func settingTheTextWholeForgetsTheParenthesesThatWereFilledIn() {
        type("select cou")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(editor.string == "select count()")
        editor.string = "select count(abc)"
        editor.setSelectedRange(NSRange(location: 13, length: 0))
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "select countabc)")
        // Nor is a closing one stepped over where one used to be.
        editor.string = ""
        type("select cou")
        press(#selector(NSResponder.insertTab(_:)))
        editor.string = "select count(a))"
        editor.setSelectedRange(NSRange(location: 14, length: 0))
        type(")")
        #expect(editor.string == "select count(a)))")
    }

    @Test func returnInTheParenthesesThatWereFilledInSplitsThem() {
        type("select cou")
        press(#selector(NSResponder.insertTab(_:)))
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "select count(\n\t\n)")
        #expect(editor.selectedRange() == NSRange(location: 15, length: 0))
    }

    @Test func optionDeleteStopsAtAMark() {
        func left(_ text: String, times: Int = 1) -> String {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            for _ in 0..<times { press(#selector(NSResponder.deleteWordBackward(_:))) }
            return editor.string
        }
        #expect(left("from identity.customer_users") == "from identity.")
        #expect(left("from identity.customer_users", times: 2) == "from identity")
        #expect(left("from identity.customer_users", times: 3) == "from ")
        #expect(left("from orders  ") == "from ")
        #expect(left("a = 'b'") == "a = 'b")
        #expect(left("id::uuid") == "id::")
        #expect(left("a\n  b") == "a\n  ")
        #expect(left("a\n  ") == "a\n")
        #expect(left("a\n") == "a")
        #expect(left("nombre_año") == "")
        #expect(left("") == "")
        // The parenthesis is a mark like any other, and takes its other half.
        editor.string = "select count()"
        editor.setSelectedRange(NSRange(location: 13, length: 0))
        nextEvent()
        press(#selector(NSResponder.deleteWordBackward(_:)))
        #expect(editor.string == "select count")
        editor.undoManager?.undo()
        #expect(editor.string == "select count()")
    }

    @Test func aParenthesisThatClosesSomethingElseIsTyped() {
        type("select roun")
        press(#selector(NSResponder.insertTab(_:)))
        type("(1 + 2)")
        #expect(editor.string == "select round((1 + 2))")
        type(")")
        #expect(editor.string == "select round((1 + 2))")

        editor.selectAll(nil)
        type("select conca")
        press(#selector(NSResponder.insertTab(_:)))
        type("':)'")
        #expect(editor.string == "select concat(':)')")

        // One the user wrote is not stepped over.
        editor.selectAll(nil)
        type("select (1)")
        editor.setSelectedRange(NSRange(location: 9, length: 0))
        type(")")
        #expect(editor.string == "select (1))")
    }

    /// The text in bold: the argument being written.
    private var bold: [String] {
        let text = editor.parameterHint.text
        var found: [String] = []
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { font, range, _ in
            guard let font = font as? NSFont, NSFontManager.shared.traits(of: font).contains(.boldFontMask) else { return }
            found.append((text.string as NSString).substring(with: range).replacingOccurrences(of: "\u{a0}", with: " "))
        }
        return found
    }

    @Test func theHintShowsInACallAndFollowsTheCursor() {
        sql.names = { routines }
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        type("select get_us")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(editor.parameterHint.isOpen)
        #expect(bold == ["_customer uuid", "_customer uuid"])
        type("x, 1")
        #expect(bold == ["[_limit integer = 50]"])
        type(")")
        #expect(editor.string == "select get_users(x, 1)")
        #expect(!editor.parameterHint.isOpen)
        editor.setSelectedRange(NSRange(location: 18, length: 0))
        #expect(editor.parameterHint.isOpen)
        window.makeFirstResponder(nil)
        #expect(!editor.parameterHint.isOpen)
    }

    private func caret(_ location: Int) -> NSRect {
        editor.firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
    }
    private var caret: NSRect { caret(editor.selectedRange().location) }
    private var hintText: String { editor.parameterHint.text.string.replacingOccurrences(of: "\u{a0}", with: " ") }
    private func startHints() {
        sql.names = { routines }
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    }

    @Test func theCurrentParameterHasAColorAndTheRestIsFainter() throws {
        startHints()
        type("select get_users(x, ")
        let colors = try #require(editor.colors)
        let text = editor.parameterHint.text
        // The return type is not there.
        #expect(hintText == """
            get_users(_customer uuid, [_limit integer = 50], [_offset integer = 0])
            get_users(_customer uuid)
            """)
        func color(_ words: String) -> NSColor? {
            let at = (hintText as NSString).range(of: words).location
            return text.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor
        }
        #expect(color("[_limit") == colors.parameter)
        #expect(bold == ["[_limit integer = 50]"])
        // One that may be left out is no fainter than one that may not.
        let fill = try #require(editor.backgroundColor.blended(withFraction: 0.07, of: colors.text))
        let faint = fill.blended(withFraction: 0.6, of: colors.text)
        #expect(faint != nil && color("_customer") == faint)
        #expect(color("[_offset") == faint)
    }

    @Test func onTheOpeningLineTheHintStaysAboveAndDoesNotMove() throws {
        startHints()
        type("\n\nselect get_users(")
        let open = editor.selectedRange().location - 1
        let start = try #require(editor.parameterHint.frame?.origin)
        #expect(start.y >= caret(open).maxY)
        for character in "x, 1, 2" {
            type(String(character))
            #expect(editor.parameterHint.frame?.minX == start.x)
            #expect((editor.parameterHint.frame?.minY ?? 0) >= caret(open).maxY)
        }
    }

    @Test func onALaterLineTheHintIsToItsRightAndMovesOnlyWhenTheTypingGetsClose() throws {
        startHints()
        type("select get_users(\n")
        let line = editor.selectedRange().location
        #expect(hintText == "_customer uuid  1 of 1, +1 more")
        #expect(bold == ["_customer uuid  "])
        type("x,\n1,\n")
        #expect(hintText == "_offset integer  3 of 3")
        var frame = try #require(editor.parameterHint.frame)
        #expect(abs(frame.midY - caret.midY) <= 1)
        #expect(frame.minX > caret(line + 2).maxX)

        var moves = 0
        for _ in 0..<20 {
            type("7")
            let next = try #require(editor.parameterHint.frame)
            #expect(next.minX > caret.maxX)
            if next.minX != frame.minX { moves += 1 }
            frame = next
        }
        #expect((1...4).contains(moves))
        // Deleting leaves it where it is.
        editor.deleteBackward(nil)
        #expect(editor.parameterHint.frame == frame)
        // Back on the opening line, all of it is above again.
        editor.setSelectedRange(NSRange(location: line - 1, length: 0))
        #expect(hintText.hasPrefix("get_users("))
        #expect((editor.parameterHint.frame?.minY ?? 0) >= caret.maxY)
    }

    @Test func theHintClearsTheLinesAboveAndBelow() throws {
        startHints()
        let above = "select get_users(aaaaaa,"
        let below = "3) from longer_ones l"
        func place(_ sql: String) throws -> NSRect {
            editor.string = sql.replacingOccurrences(of: "|", with: "")
            editor.setSelectedRange(NSRange(location: (sql as NSString).range(of: "|").location, length: 0))
            return try #require(editor.parameterHint.frame)
        }
        let first = try place("\(above)\n1|")
        #expect(first.minX > caret((above as NSString).length).maxX)
        #expect(abs(first.midY - caret.midY) <= 1)
        let second = try place("select get_users(\nx, 1|,\n\(below)")
        #expect(second.minX > caret((editor.string as NSString).length).maxX)
        #expect(abs(second.midY - caret.midY) <= 1)
        // Those farther away do not count.
        let third = try place("select get_users(\nx, 1|,\n2,\n\(below)")
        #expect(third.minX < second.minX)
    }

    @Test func theHintGoesAboveTheLineWhenItDoesNotFitBesideIt() throws {
        startHints()
        let filler = String(repeating: "7", count: 40)
        func place(_ sql: String) throws -> NSRect {
            editor.string = sql
            editor.setSelectedRange(NSRange(location: (sql as NSString).range(of: "@").location, length: 0))
            return try #require(editor.parameterHint.frame)
        }
        for sql in [
            "\n\nselect get_users(\nx, 1, \(filler)@", "\n\nselect get_users(\n\(filler), 1,\n@",
            // Lines that wrap: the one below, and its own.
            "\n\nselect get_users(\nx, 1, @\n\(filler) \(filler)", "\n\nselect get_users(\nx, 1, @\(filler) \(filler)",
        ] {
            let frame = try place(sql)
            #expect(frame.minY >= caret.maxY, "\(sql)")
            #expect(hintText == "_offset integer  3 of 3", "\(sql)")
        }
    }

    @Test func theCurrentParameterStandsOutInEveryTheme() throws {
        func luminance(_ color: NSColor) throws -> Double {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            func linear(_ value: CGFloat) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for (theme, isDark) in Theme.builtIns.flatMap({ [($0, true), ($0, false)] }) {
            var appearance = Appearance()
            appearance.use(theme)
            appearance.systemIsDark = isDark
            let background = try luminance(appearance.backgroundColor)
            let color = try luminance(EditorColors(appearance).parameter)
            let contrast = (max(background, color) + 0.05) / (min(background, color) + 0.05)
            #expect(contrast >= 3, "\(theme.name), \(isDark ? "dark" : "light")")
        }
    }

    @Test func whatIsTurnedOffStaysAway() {
        func start(_ change: (inout Appearance) -> Void) {
            var appearance = Appearance()
            change(&appearance)
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
            sql.assistance = EditorAssistance(appearance)
        }
        start { $0.databaseCompletesObjects = false }
        type("select * from ord")
        #expect(!editor.completions.isOpen)
        start { $0.databaseCompletesObjects = false }
        type("select cou")
        #expect(offered == ["count()"])

        sql.names = { routines }
        // Hints are another matter.
        start { $0.databaseCompletesObjects = false }
        type("select get_users(")
        #expect(editor.parameterHint.isOpen)
        start { $0.databaseHintsParameters = false }
        type("select get_us")
        #expect(editor.completions.isOpen)
        type("ers(")
        #expect(!editor.parameterHint.isOpen)

        // All of it, though the other two are still on.
        start { $0.databaseCompletes = false }
        type("sel")
        editor.complete(nil)
        #expect(!editor.completions.isOpen)
        type("ect get_users(")
        #expect(!editor.parameterHint.isOpen)
        #expect(!EditorAssistance({ var off = Appearance(); off.databaseCompletes = false; return off }()).usesNames)
    }

    @Test func escapeHidesTheHintUntilAnotherCall() {
        sql.names = { routines }
        var canceled = 0
        editor.onCancel = { canceled += 1 }
        type("select get_users(")
        #expect(editor.parameterHint.isOpen)
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(!editor.parameterHint.isOpen)
        #expect(canceled == 0)
        type("1, 2")
        #expect(!editor.parameterHint.isOpen)
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(canceled == 1)
        type("), get_users(")
        #expect(editor.parameterHint.isOpen)
        // Return stays a new line: between the parentheses, which are an empty pair.
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string.hasSuffix("get_users(\n\t\n)"))
        #expect(editor.selectedRange().location == editor.string.utf16.count - 2)
        #expect(editor.parameterHint.isOpen)
    }

    @Test func returnThatAcceptsACompletionOnlyAcceptsIt() {
        type("  select * from ord")
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "  select * from orders")
        // With the word written out already it is a new line.
        editor.selectAll(nil)
        type("  select * from orders")
        #expect(editor.completions.isOpen)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "  select * from orders\n  ")
    }

    private nonisolated static let toLineStart = [
        #selector(NSResponder.moveToLeftEndOfLine(_:)), #selector(NSResponder.moveToBeginningOfLine(_:)),
    ]
    @Test(arguments: toLineStart)
    func aRowOfALineThatWrapsKeepsItsOwnStart(_ move: Selector) throws {
        editor.string = "    " + Array(repeating: "word", count: 60).joined(separator: " ")
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        press(move)
        let row = editor.selectedRange().location
        #expect(row > 4)
        press(move)
        #expect(editor.selectedRange().location == row)
    }

    @Test func shiftTabKeepsTheParenthesisThatWasFilledIn() {
        type("    select cou")
        press(#selector(NSResponder.insertTab(_:)))
        press(#selector(NSResponder.insertBacktab(_:)))
        #expect(editor.string == "select count()")
        type(")")
        #expect(editor.string == "select count()")
        #expect(editor.selectedRange().location == 14)
    }

    @Test func acceptingIsUndoneByItself() {
        type("select * from ord")
        nextEvent()
        #expect(editor.completions.isOpen)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "select * from orders")
        editor.undoManager?.undo()
        #expect(editor.string == "select * from ord")
    }

    @Test func arrowsGoRoundAndOnlyWhileItIsOpen() {
        type("select * from ord")
        press(#selector(NSResponder.moveUp(_:)))
        #expect(editor.completions.selected?.text == "orders_of()")
        press(#selector(NSResponder.moveDown(_:)))
        #expect(editor.completions.selected?.text == "orders")
        #expect(editor.selectedRange().location == 17)
    }

    @Test func escapeDismissesUntilAnotherWord() {
        var canceled = 0
        editor.onCancel = { canceled += 1 }
        type("select * from or")
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(!editor.completions.isOpen)
        #expect(canceled == 0)
        type("d")
        #expect(!editor.completions.isOpen)
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(canceled == 1)
        type(" wh")
        #expect(offered == ["where", "when"])
    }

    @Test func returnAfterAWholeWordIsANewLine() {
        type("select * from orders")
        #expect(editor.completions.isOpen)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "select * from orders\n")
        type("select * from orders")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(!editor.completions.isOpen)
        #expect(editor.string == "select * from orders\nselect * from orders\t")
    }

    @Test func tabAfterAWholeWordIsATabAtTheFirstPress() {
        for text in ["when", "case when 1 then", "WHEN"] {
            editor.selectAll(nil)
            type(text)
            #expect(editor.completions.isOpen, "\(text)")
            press(#selector(NSResponder.insertTab(_:)))
            #expect(editor.string == text + "\t" && !editor.completions.isOpen, "\(text)")
        }
        // One that is not finished is completed, and so is another row than the one written.
        editor.selectAll(nil)
        type("whe")
        let first = offered.first
        press(#selector(NSResponder.insertTab(_:)))
        #expect(editor.string == first && !editor.completions.isOpen)
        editor.selectAll(nil)
        type("select * from orders")
        #expect(offered == ["orders", "orders_of()"])
        press(#selector(NSResponder.moveDown(_:)))
        press(#selector(NSResponder.insertTab(_:)))
        #expect(editor.string == "select * from orders_of()")
    }

    @Test func deletingKeepsTheListAndLeavingClosesIt() {
        type("select * from ordx")
        #expect(!editor.completions.isOpen)
        press(#selector(NSResponder.deleteBackward(_:)))
        type("e")
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(offered == ["orders", "order_totals", "orders_of()"])
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(!editor.completions.isOpen)
        editor.setSelectedRange(NSRange(location: 17, length: 0))
        type("e")
        #expect(editor.completions.isOpen)
        window.makeFirstResponder(nil)
        #expect(!editor.completions.isOpen)
    }

    @Test func itCanBeAskedForWithNothingTyped() {
        type("select * from ")
        #expect(!editor.completions.isOpen)
        editor.complete(nil)
        #expect(offered.contains("customers"))
    }
}
