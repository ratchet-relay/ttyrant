import DatabaseDriver
import MySQLDriver
import PostgresDriver
import Testing
@testable import TTYrantUI

@Suite struct RoutineStatementTests {
    private func statement(_ sql: String, _ driver: any DatabaseDriver) throws -> RoutineStatement {
        RoutineStatement(sql, dialect: driver.dialect, syntax: try #require(driver.capabilities.routineSyntax))
    }

    /// The text after a change, which has to read as what was asked for.
    private func changed(
        _ sql: String, _ driver: any DatabaseDriver, _ change: (inout RoutineHeader) -> Void
    ) throws -> String {
        var statement = try statement(sql, driver)
        let old = try #require(statement.header)
        var new = old
        change(&new)
        statement.change(from: old, to: new, startingBody: driver.startingBody)
        #expect(statement.header == new)
        return statement.text
    }

    private let full = """
        CREATE OR REPLACE FUNCTION shop."Add It"(
            a integer, -- the first, of (two)
            INOUT "B b" numeric(10, 2) DEFAULT round(1.5, 0),
            double precision,
            VARIADIC rest text[] = '{a,b}'
        ) RETURNS SETOF shop.item
        AS $f$ BEGIN RETURN; END; $f$
        LANGUAGE plpgsql STABLE RETURNS NULL ON NULL INPUT SECURITY DEFINER SET search_path = shop;
        """

    @Test func everythingBeforeAPostgresBodyIsRead() throws {
        let header = try #require(try statement(full, PostgresDriver()).header)
        #expect(
            header
                == RoutineHeader(
                    kind: .function, name: "Add It",
                    arguments: [
                        .init(name: "a", type: "integer"),
                        .init(mode: "INOUT", name: "B b", type: "numeric(10, 2)", defaultValue: "round(1.5, 0)"),
                        .init(name: "", type: "double precision"),
                        .init(mode: "VARIADIC", name: "rest", type: "text[]", defaultValue: "'{a,b}'"),
                    ],
                    returns: "shop.item", returnsSet: true, language: "plpgsql", options: [1, 1, 1]))
    }

    @Test func everythingBeforeAMySQLBodyIsRead() throws {
        let function = """
            CREATE DEFINER=`root`@`%` FUNCTION `f`(`in x` decimal(10,2), y int unsigned) RETURNS varchar(10) CHARACTER SET utf8mb4
            READS SQL DATA DETERMINISTIC COMMENT 'not NO SQL' SQL SECURITY INVOKER
            BEGIN DECLARE no int; RETURN 1; END
            """
        #expect(
            try statement(function, MySQLDriver()).header
                == RoutineHeader(
                    kind: .function, name: "f",
                    arguments: [.init(name: "in x", type: "decimal(10,2)"), .init(name: "y", type: "int unsigned")],
                    returns: "varchar(10) CHARACTER SET utf8mb4", options: [1, 2, 1]))
        let procedure = "CREATE PROCEDURE p(IN a INT, OUT b SET('x','y')) NOT DETERMINISTIC UPDATE t SET a = 1 -- NO SQL"
        #expect(
            try statement(procedure, MySQLDriver()).header
                == RoutineHeader(
                    kind: .procedure, name: "p",
                    arguments: [.init(mode: "IN", name: "a", type: "INT"), .init(mode: "OUT", name: "b", type: "SET('x','y')")],
                    options: [0, 0, 0]))
        #expect(try statement("CREATE FUNCTION f() RETURNS SET('a') RETURN 'a'", MySQLDriver()).header?.returns == "SET('a')")
    }

    @Test func whatIsNoStatementReadsAsNone() throws {
        for sql in ["", "SELECT 1", "CREATE FUNCTION", "CREATE FUNCTION f(a int", "CREATE VIEW v AS SELECT f(1)", "CREATE FUNCTION a b()"] {
            #expect(try statement(sql, PostgresDriver()).header == nil, "\(sql)")
        }
        // Being typed, it still has its fields.
        #expect(try statement("CREATE FUNCTION shop.()", PostgresDriver()).header?.name == "")
        #expect(try statement("CREATE FUNCTION f(a int, ) RETURNS", PostgresDriver()).header?.arguments.count == 2)
    }

    @Test func aChangeLeavesTheRestAsItWas() throws {
        let driver = PostgresDriver()
        #expect(try changed(full, driver) { $0.name = "plain" } == full.replacingOccurrences(of: "\"Add It\"", with: "plain"))
        #expect(
            try changed(full, driver) { $0.arguments[1].mode = "OUT" }
                == full.replacingOccurrences(of: "INOUT \"B b\"", with: "OUT \"B b\""))
        #expect(try changed(full, driver) { $0.arguments.remove(at: 2) } == full.replacingOccurrences(of: "    double precision,\n", with: ""))
        #expect(
            try changed(full, driver) { $0.arguments.append(.init(name: "z", type: "int")) }
                == full.replacingOccurrences(of: "'{a,b}'\n", with: "'{a,b}',\n    z int\n"))
        #expect(try changed(full, driver) { $0.options = [0, 0, 0] }.contains("LANGUAGE plpgsql SET search_path"))
        #expect(try changed(full, driver) { $0.returnsSet = false }.contains(") RETURNS shop.item\nAS $f$"))
        #expect(try changed(full, driver) { $0.returns = ""; $0.returnsSet = false }.contains(")\nAS $f$"))
        // The body is the user's by now.
        #expect(try changed(full, driver) { $0.language = "sql" }.contains("$f$ BEGIN RETURN; END; $f$\nLANGUAGE sql"))
    }

    @Test func argumentsComeAndGo() throws {
        let one = "CREATE PROCEDURE p() BEGIN END"
        let two = try changed(one, MySQLDriver()) { $0.arguments = [.init(name: "a", type: "INT")] }
        #expect(two == "CREATE PROCEDURE p(a INT) BEGIN END")
        let three = try changed(two, MySQLDriver()) { $0.arguments.append(.init(mode: "OUT", name: "B", type: "INT")) }
        #expect(three == "CREATE PROCEDURE p(a INT, OUT `B` INT) BEGIN END")
        #expect(try changed(three, MySQLDriver()) { $0.arguments.removeLast() } == two)
        #expect(try changed(two, MySQLDriver()) { $0.arguments = [] } == one)
        #expect(try changed(three, MySQLDriver()) { $0.arguments.swapAt(0, 1) }.hasSuffix("a INT) BEGIN END"))
    }

    @Test func clausesComeAndGo() throws {
        let driver = PostgresDriver()
        let template = try #require(driver.template(creating: .function, named: "f"))
        let stable = try changed(template, driver) { $0.options[0] = 1 }
        #expect(stable == template.replacingOccurrences(of: "integer\n", with: "integer\nSTABLE\n"))
        #expect(try changed(stable, driver) { $0.options[0] = 0 } == template)
        #expect(try changed(try changed(template, driver) { $0.returns = "" }, driver) { $0.returns = "integer" } == template)
    }

    /// Until it is touched, the body goes along with what is around it.
    @Test func aStartingBodyFollows() throws {
        let driver = PostgresDriver()
        let template = try #require(driver.template(creating: .function, named: "f"))
        #expect(template.contains("RETURN NULL;"))
        #expect(try !changed(template, driver) { $0.returns = "void" }.contains("RETURN NULL;"))
        #expect(try !changed(template, driver) { $0.arguments = [.init(mode: "OUT", name: "a", type: "int")] }.contains("RETURN NULL;"))
        let sql = try changed(template, driver) { $0.language = "sql" }
        #expect(sql.contains("$$\nSELECT NULL::integer;\n$$"))
        // As the name of a language is typed.
        #expect(try changed(try changed(template, driver) { $0.language = "pl" }, driver) { $0.language = "plpgsql" } == template)
        let touched = template.replacingOccurrences(of: "NULL;", with: "1;")
        #expect(try changed(touched, driver) { $0.returns = "void" }.contains("RETURN 1;"))
        let made = try changed(try #require(MySQLDriver().template(creating: .function, named: "f")), MySQLDriver()) {
            $0.kind = .procedure
            $0.returns = ""
        }
        #expect(made == "CREATE PROCEDURE f()\nDETERMINISTIC\nBEGIN\n    -- Your code goes here.\nEND;\n")
    }
}
