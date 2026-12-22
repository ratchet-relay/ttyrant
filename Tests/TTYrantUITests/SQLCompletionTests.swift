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
    @Test(arguments: [
        "select * from or|", "select * from customers c join or|", "insert into or|", "update or|", "delete from or|",
        "select * from customers, or|", "select 1; select * from or|", "drop table or|",
        "select * from customers c join orders o on c.id = o.id, or|",
    ])
    func tablesComeWhereATableGoes(_ sql: String) {
        #expect(texts(sql) == ["orders", "order_totals"])
    }

    @Test func tablesOfOtherSchemasBringTheirSchemaAndSchemasComeAfter() {
        #expect(texts("select * from lea|") == ["sales.leads"])
        #expect(texts("select * from sal|") == ["sales"])
        #expect(texts("select * from sales.|") == ["leads"])
        #expect(texts("select * from pg_c|") == ["pg_catalog"])
        #expect(texts("select * from pg_catalog.pg|") == ["pg_class"])
        // Where names land is not known: every one says its schema.
        #expect(texts("select * from orders|", names: names(schema: nil)) == ["public.orders"])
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

    @Test func theUsersOwnFunctionsAreOfferedWithTheirArguments() {
        let own = complete("select orders_|")?.items.first
        #expect(own?.text == "orders_of()" && own?.caretFromEnd == 1 && own?.detail == "(customer integer) → integer")
        #expect(complete("select sales.w|")?.items.map(\.text) == ["won()"])
        #expect(texts("select wo|") == ["sales.won()"])
        // Only a trigger calls it.
        #expect(!texts("select tou|").contains("touch()"))
        #expect(texts("call ti|") == ["tidy()"])
        #expect(texts("call public.|") == ["tidy()"])
        #expect(!texts("select tid|").contains("tidy()"))
        #expect(texts("select * from orders_|") == [])
    }

    @Test func aNameOfTheUsersOwnIsLeftAlone() {
        #expect(complete("select * from orders o|") == nil)
        #expect(complete("select id as na|") == nil)
        #expect(complete("select count(*) n|") == nil)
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
        #expect(texts("select * from \"or|") == ["\"orders\"", "\"order_totals\""])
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

@MainActor
@Suite struct QueryEditorCompletionTests {
    private let editor = QueryTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    private let window = NSWindow(
        contentRect: NSRect(x: 100, y: 300, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)

    init() {
        window.isReleasedWhenClosed = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.names = { names() }
        editor.dialect = .postgres
        editor.colors = SQLColors(Appearance())
        window.contentView = editor
        window.makeFirstResponder(editor)
    }

    private func type(_ text: String) {
        for character in text { editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }
    private func press(_ selector: Selector) { editor.doCommand(by: selector) }
    private var offered: [String] { editor.completions.completion?.items.map(\.text) ?? [] }

    @Test func returnAndTabAcceptWhatIsSelected() {
        type("select * from ord")
        #expect(offered == ["orders", "order_totals"])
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

    @Test func acceptingIsUndoneByItself() {
        type("select * from ord")
        // A key press is an event of its own, and undo goes by events.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        #expect(editor.completions.isOpen)
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.string == "select * from orders")
        editor.undoManager?.undo()
        #expect(editor.string == "select * from ord")
    }

    @Test func arrowsGoRoundAndOnlyWhileItIsOpen() {
        type("select * from ord")
        press(#selector(NSResponder.moveUp(_:)))
        #expect(editor.completions.selected?.text == "order_totals")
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
        #expect(editor.string == "select * from orders\nselect * from orders")
    }

    @Test func deletingKeepsTheListAndLeavingClosesIt() {
        type("select * from ordx")
        #expect(!editor.completions.isOpen)
        press(#selector(NSResponder.deleteBackward(_:)))
        type("e")
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(offered == ["orders", "order_totals"])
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
