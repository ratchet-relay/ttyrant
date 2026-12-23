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
}
