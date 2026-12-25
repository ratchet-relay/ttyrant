import DatabaseDriver
import Testing

@Suite struct TriggerStatementTests {
    private let folding = SQLDialect(keywords: ["select"], foldsBareNames: true)
    private let backticks = SQLDialect(keywords: [], identifierQuotes: [.init("`", "`")])

    @Test func theNameIsReadAsTheDatabaseWillHaveIt() {
        #expect(folding.triggerName(in: "CREATE TRIGGER Touch BEFORE INSERT ON t") == "touch")
        #expect(folding.triggerName(in: "create or replace constraint trigger \"Touch \"\"It\" after insert on t") == "Touch \"It")
        #expect(backticks.triggerName(in: "CREATE TRIGGER Touch BEFORE INSERT ON t") == "Touch")
        #expect(backticks.triggerName(in: "CREATE TRIGGER IF NOT EXISTS `shop`.`a``b` BEFORE INSERT ON t") == "a`b")
        // The one who made it is no name of its.
        #expect(backticks.triggerName(in: "CREATE DEFINER=`trigger`@`%` TRIGGER `real` BEFORE INSERT ON t") == "real")
    }

    @Test func aStatementWithoutANameHasNone() {
        #expect(folding.triggerName(in: "") == nil)
        #expect(folding.triggerName(in: "CREATE TRIGGER ") == nil)
        #expect(folding.triggerName(in: "CREATE TRIGGER \"half") == nil)
        #expect(folding.triggerName(in: "CREATE FUNCTION f()") == nil)
        #expect(folding.triggerStatement("CREATE TRIGGER ", named: "x") == "CREATE TRIGGER ")
    }

    @Test func aNewNameIsWrittenAsANameIs() {
        let statement = "CREATE TRIGGER old BEFORE INSERT ON old FOR EACH ROW EXECUTE FUNCTION old()"
        #expect(
            folding.triggerStatement(statement, named: "New One")
                == "CREATE TRIGGER \"New One\" BEFORE INSERT ON old FOR EACH ROW EXECUTE FUNCTION old()")
        #expect(folding.triggerStatement(statement, named: "select").hasPrefix("CREATE TRIGGER \"select\" BEFORE"))
        #expect(
            backticks.triggerStatement("CREATE TRIGGER `shop`.`old` BEFORE INSERT ON t FOR EACH ROW SET @a = 1", named: "plain")
                == "CREATE TRIGGER `shop`.plain BEFORE INSERT ON t FOR EACH ROW SET @a = 1")
    }

    @Test func aTriggerSaysWhichFunctionItRuns() {
        func run(_ sql: String) -> String? {
            folding.functionRun(byTrigger: sql).map { "\($0.kind.rawValue) \($0.schema ?? "-") \($0.name)" }
        }
        #expect(run("CREATE TRIGGER t BEFORE INSERT ON x FOR EACH ROW EXECUTE FUNCTION shop.Touch()") == "function shop touch")
        #expect(run("create trigger t after delete on function for each row execute procedure \"Touch It\"('a')") == "function - Touch It")
        #expect(run("CREATE TRIGGER t BEFORE INSERT ON x FOR EACH ROW EXECUTE FUNCTION ") == nil)
        #expect(run("CREATE TRIGGER t BEFORE INSERT ON x FOR EACH ROW EXECUTE") == nil)
        #expect(run("CREATE TRIGGER t BEFORE INSERT ON x") == nil && run("") == nil)
    }

    @Test func aRoutineIsNamedByItsStatement() {
        func made(_ sql: String, _ dialect: SQLDialect) -> String? {
            dialect.routineCreated(by: sql).map { "\($0.kind.rawValue) \($0.schema ?? "-") \($0.name)" }
        }
        #expect(made("CREATE OR REPLACE FUNCTION shop.\"Add It\"(a int)", folding) == "function shop Add It")
        #expect(made("-- the function old\n/* procedure x */ create procedure Tidy()", folding) == "procedure - tidy")
        #expect(made("CREATE DEFINER=`function`@`%` FUNCTION `a``b`() RETURNS int", backticks) == "function - a`b")
        #expect(made("CREATE PROCEDURE p() COMMENT 'function f' SELECT 1", backticks) == "procedure - p")
        #expect(made("CREATE DEFINER=\"a\"@\"%\" FUNCTION \"twice\"()", backticks) == "function - twice")
        #expect(made("select 1", folding) == nil && made("CREATE FUNCTION ", folding) == nil)
        #expect(backticks.routineStatement("CREATE FUNCTION `shop`.`f`(f int) RETURNS int RETURN f", named: "New One")
            == "CREATE FUNCTION `New One`(f int) RETURNS int RETURN f")
        #expect(backticks.routineStatement("SELECT 1", named: "x") == nil)
    }

    @Test func aCallHasAnArgumentToALine() {
        #expect(CallArgument.call("SELECT f", []) == "SELECT f();\n")
        #expect(CallArgument.call("CALL p", [.init("NULL", note: "a\nb"), .init("1", note: "")])
            == "CALL p(\n    NULL, -- a b\n    1\n);\n")
        #expect("a; \n;\n".withoutLastSemicolon == "a" && ";".withoutLastSemicolon == "")
    }
}
