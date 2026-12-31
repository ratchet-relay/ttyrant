import AppKit
import DatabaseDriver
import SQLServerDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

/// What the editor makes of T-SQL. How it runs is in `QueryPaneTests`, and how it indents in `CodeEditorKeysTests`.
@Suite struct TransactSQLTests {
    /// Each token as its kind and its text.
    private func tokens(_ text: String, _ kinds: Set<String> = []) -> [String] {
        SQLTokenizer.tokens(in: text, dialect: .sqlServer).map { "\($0.kind):\((text as NSString).substring(with: $0.range))" }
            .filter { token in kinds.isEmpty || kinds.contains { token.hasPrefix($0 + ":") } }
    }

    @Test func variablesTemporaryTablesAndNamesInBrackets() {
        #expect(tokens("select @id, @@rowcount from #order where [group by] = N'it''s' and @select > $1.50") == [
            "keyword:select", "parameter:@id", "parameter:@@rowcount", "keyword:from", "keyword:where", "quotedIdentifier:[group by]",
            "string:N'it''s'", "keyword:and", "parameter:@select", "number:$1.50",
        ])
        #expect(tokens("select a@select, b#from, [a]]b] /* a /* b */ c */ from ##t") == [
            "keyword:select", "quotedIdentifier:[a]]b]", "comment:/* a /* b */ c */", "keyword:from",
        ])
        #expect(tokens("begin try exec p end try begin catch throw end catch", ["keyword"]).count == 10)
        // Another dialect reads them as it did.
        #expect(SQLTokenizer.tokens(in: "@id #t N'a'", dialect: .postgres).map(\.kind) == [.string])
    }

    @Test func typesWhereATypeGoes() {
        func types(_ text: String) -> [String] { tokens(text, ["typeName"]).map { String($0.dropFirst("typeName:".count)) } }
        #expect(types("declare @a int = 1, @b nvarchar(50) = N'x', @c as date, @t table (d money not null)") == ["int", "nvarchar", "date", "money"])
        #expect(types("create procedure p @a int = 1 output, @b dbo.ids readonly, @c text output as select 1") == ["int", "text"])
        #expect(types("select convert(date, a), try_convert(xml, b), cast(c as bit), date from t") == ["date", "xml", "bit"])
        #expect(types("create table t (sequence int, offset bigint not null, row money, next date)") == ["int", "bigint", "money", "date"])
        #expect(types("create table t (id int identity(1, 1), g uniqueidentifier rowguidcol)") == ["int", "uniqueidentifier"])
    }

    @Test(arguments: [
        ("CustomerID", "CustomerID"), ("orders", "orders"), ("_a1", "_a1"), ("Order", "[Order]"), ("GROUP", "[GROUP]"), ("Order Details", "[Order Details]"),
        ("a]b", "[a]]b]"), ("1a", "[1a]"), ("é", "[é]"), ("#Orders", "#Orders"), ("##o", "##o"), ("###", "[###]"), ("#", "[#]"), ("a#b", "[a#b]"), ("", "[]"),
        ("Try_Convert", "[Try_Convert]"), ("output", "output"),
    ])
    func aNameHasBracketsOnlyWhereItNeedsThem(name: String, written: String) {
        #expect(SQLDialect.sqlServer.identifier(name) == written)
    }

    @Test func otherDatabasesQuoteCapitals() {
        #expect(SQLDialect.postgres.identifier("CustomerID") == "\"CustomerID\"" && SQLDialect.mysql.identifier("CustomerID") == "`CustomerID`")
        #expect(SQLDialect.postgres.identifier("#t") == "\"#t\"")
    }

    @Test func anErrorMarksTheWholeName() {
        func marked(_ sql: String, _ name: String) -> String {
            let range = QueryText.errorMark(NSRange(location: (sql as NSString).range(of: name).location, length: 1), in: sql, dialect: .sqlServer)
            return (sql as NSString).substring(with: range)
        }
        #expect(marked("select a from [Order Details]", "Details") == "[Order Details]")
        #expect(marked("select @total from #orders", "total") == "@total" && marked("select @total from #orders", "orders") == "#orders")
        #expect(marked("select a from dbo.ordrs", "ordrs") == "dbo.ordrs")
    }

    // MARK: Completion

    private static func table(_ name: String, _ columns: [String]) -> CatalogNode {
        CatalogNode(name: name, kind: "table", children: columns.map { CatalogNode(name: $0, kind: "column", detail: "int") })
    }

    private let names = SQLCompletion.Names(
        catalog: [CatalogNode(name: "dbo", kind: "schema", children: [
            table("Orders", ["OrderID", "Placed"]), table("Customers", ["CustomerID", "Email"]), CatalogNode(name: "Tidy", kind: "procedure", signature: "@days int"),
        ])], schema: "dbo", database: "shop")

    /// What is offered at the `|`.
    private func items(_ marked: String, isAsked: Bool = false) -> [SQLCompletion.Item] {
        let cursor = (marked as NSString).range(of: "|").location
        return SQLCompletion.at(
            cursor, in: marked.replacingOccurrences(of: "|", with: ""), dialect: .sqlServer, names: names, isAsked: isAsked)?.items ?? []
    }
    private func texts(_ marked: String, isAsked: Bool = false) -> [String] { items(marked, isAsked: isAsked).map(\.text) }

    @Test func variablesOfTheBatchAreOffered() {
        let script = "declare @old int\nGO\ndeclare @total money, @Tax as int -- @no\nselect '@nor', "
        #expect(texts(script + "@t|") == ["@total", "@Tax", "@@textsize", "@@trancount"].filter { !$0.hasPrefix("@@") })
        #expect(items(script + "@|").prefix(2).map(\.detail) == ["money", "int"])
        #expect(!texts(script + "@|").contains("@old") && texts(script + "@@row|") == ["@@rowcount"])
        // What is typed whole is first, so that Return does not write another.
        #expect(texts("declare @ab int, @a int\nselect @a|") == ["@a", "@ab"])
        #expect(texts("select @a|") == [])
    }

    @Test func temporaryTablesOutliveTheirBatch() {
        #expect(texts("create table #orders (a int)\nGO\nselect * from #o|") == ["#orders"])
        #expect(texts("select * into #new from Orders\ndrop table #|") == ["#new"])
        #expect(texts("select #o| from Orders where 1 = '#orders'") == [])
    }

    @Test func aQueryIsCompletedByItsOwnTables() {
        // With no semicolon, and with a `GO`.
        for between in ["\n", ";\n", "\nGO\n"] {
            #expect(texts("select * from Orders\(between)select Cu| from Customers\(between)select * from Orders").contains("CustomerID"), "\(between)")
            #expect(!texts("select * from Orders\(between)select OrderI| from Customers\(between)select * from Orders").contains("OrderID"), "\(between)")
        }
        #expect(texts("select * from Orders o where exists (select 1 from Customers c where o.Pl|)") == ["Placed"])
        #expect(texts("select OrderID from Orders union all select 1 from Customers where Em|").first == "Email")
        // Also where the next one starts right after the cursor.
        #expect(texts("select * from Orders where Em|\nselect * from Customers") == [])
        #expect(texts("select * from Orders where Pl|\nselect * from Customers").first == "Placed")
        #expect(texts("select OrderID from Orders union all\nselect Em| from Customers\nselect * from Orders").contains("Email"))
        #expect(texts("merge Ord|").first == "Orders")
        // `GO` is written whole, and Return after it only starts a line.
        #expect(texts("select 1\ngo|") == [])
    }

    @Test(arguments: [
        "create procedure p as\nbegin\n  declare @x int|", "use shop\ndeclare @x int|", "set nocount on\ndeclare @a int = f(1, 2), @x int|",
        "create procedure p @a as int, @x int|", "use shop\ncreate or alter function f(@x int|", "create table t (sequence int|",
    ])
    func aTypeWrittenWholeIsFirst(script: String) {
        #expect(texts(script).first == "int")
    }

    @Test func aVariableThatIsUsedIsNotBeingDeclared() {
        #expect(texts("alter table t add b int\nupdate t set a = @x wh|").first == "where")
        #expect(texts("create table #t (a int)\ndelete from #t where a = @x an|").first == "and")
        #expect(texts("declare @a int\nexec p 1, @a ou|").contains("output"))
        #expect(texts("create procedure p @a int as update t set a = @a wh|").first == "where")
    }

    @Test func theSourceOfAMergeIsKnown() {
        #expect(texts("merge Orders using Cus|") == ["Customers"] && texts("merge into Orders as o using Cus|") == ["Customers"])
        #expect(texts("merge Orders using Customers c on c.Em|") == ["Email"])
        #expect(texts("create table #s (a int)\nmerge into Orders using #|") == ["#s"])
    }

    /// What `texts` gives where no catalog was read, as with SQL Server today.
    private func unread(_ marked: String) -> [SQLCompletion.Item] {
        let cursor = (marked as NSString).range(of: "|").location
        return SQLCompletion.at(cursor, in: marked.replacingOccurrences(of: "|", with: ""), dialect: .sqlServer, names: .init())?.items ?? []
    }

    @Test func aKeywordIsAGuessWhereAColumnGoes() {
        for script in ["select id, seq|", "select match|", "select 1 from t where value|", "select 1 from t order by follow|", "select f(persist|"] {
            #expect(!unread(script).isEmpty && unread(script).allSatisfy(\.isGuess), "\(script)")
        }
        // Only a keyword goes here.
        for script in ["sel|", "select 1 fro|", "begin\n  sel|", "begin try\n  sel|", "select 1 from t order b|", "select 1 from t left jo|", "insert int|"] {
            let keywords = unread(script).filter { $0.kind == .keyword }
            #expect(!keywords.isEmpty && keywords.allSatisfy { !$0.isGuess }, "\(script)")
        }
        #expect(items("select id, seq|").allSatisfy { !$0.isGuess })
    }

    @Test func aTableIsNotTakenForATemporaryOne() {
        #expect(unread("select * into #Orders from Orders|") == [])
        #expect(unread("create table #t1 (a int)\ndelete from t1|") == [])
        #expect(unread("create table #t1 (a int)\ndelete from #t|").map(\.text) == ["#t1"])
    }

    /// Until a column can be known, Return after `month` is a new line, and Tab writes the function.
    @MainActor @Test func returnWritesAFunctionOnlyOnceItIsChosen() {
        #expect(unread("select id, month|").first?.isGuess == true && items("select id, month|").first?.isGuess == false)
        let sql = SQLEditing()
        sql.dialect = .sqlServer
        sql.names = { .init() }
        let editor = sql.editor
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.frame)
        editor.fill(scroll)
        window.contentView = scroll
        window.makeFirstResponder(editor)
        let colors = EditorColors(Appearance())
        editor.look = .init(font: .monospacedSystemFont(ofSize: 12, weight: .regular), text: colors.text, colors: colors)
        func after(_ keys: [Selector]) -> String {
            editor.string = ""
            for character in "select id, month" { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
            #expect(editor.completions.isOpen)
            for key in keys { editor.doCommand(by: key) }
            return editor.string
        }
        let (newline, tab, down) = (#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)), #selector(NSResponder.moveDown(_:)))
        #expect(after([newline]) == "select id, month\n")
        #expect(after([tab]) == "select id, month()")
        #expect(after([down, newline]).hasSuffix("()"))
        editor.closeCompletions()
    }

    /// In the time of its own thread, as the other tests keep the processors busy too.
    @Test func aLongScriptIsQuick() {
        let part = "declare @a int = 1\nselect a, [b c] from #t where c = N'x' and d = @a\nif @a = 1\nbegin\n  delete t;\nend\nGO\n"
        let script = String(repeating: part, count: 1_000)
        func seconds(_ work: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            work()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        }
        let typing = seconds { #expect(texts(script + "select @@rowc|") == ["@@rowcount"]) }
        let running = seconds { #expect(QueryText.atCursor(script.utf16.count / 2, in: script, dialect: .sqlServer) == .partOfBatch) }
        print("7,000 lines: completion took \(typing) s, the statement at the cursor \(running) s")
        #expect(typing < 5 && running < 5)
    }

    @Test func whatOnlyTSQLHasIsOffered() {
        #expect(texts("declare @a nvarch|") == ["nvarchar"] && texts("declare @a int, @b uniq|") == ["uniqueidentifier"])
        #expect(texts("create procedure p @a small|").contains("smallint"))
        #expect(texts("select convert(datetimeo|") == ["datetimeoffset"] && texts("select try_cast(a as datetimeo|") == ["datetimeoffset"])
        #expect(texts("select getd|") == ["getdate()"] && texts("select datea|") == ["dateadd()"])
        #expect(texts("select * from string_s|") == ["string_split()"] && texts("select * from Orders cross apply openj|") == ["openjson()"])
        #expect(texts("exec Ti|") == ["Tidy"] && texts("exec dbo.Ti|") == ["Tidy"])
        #expect(texts("SELECT TO|").contains("TOP") && !texts("select 1 lim|").contains("limit"))
    }
}
