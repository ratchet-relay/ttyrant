import Testing

@testable import SQLServerDriver

struct SQLServerTriggerTextTests {
    private func renamed(_ text: String, table: String = "orders", columns: [String] = ["id"], isCaseSensitive: Bool = false, quotesNames: Bool = true) -> String? {
        SQLServerTriggerText(schema: "dbo", table: table, database: "shop", columns: columns, isCaseSensitive: isCaseSensitive)
            .renamed(text, to: "new ]", quotesNames: quotesNames)
    }

    @Test(arguments: [
        ("update orders set a = 1", "update [new ]]] set a = 1"),
        ("update dbo.Orders set a = 1", "update dbo.[new ]]] set a = 1"),
        ("from [dbo] . [ORDERS] o", "from [dbo] . [new ]]] o"),
        (#"from shop.dbo."orders", shop..orders"#, "from shop.dbo.[new ]]], shop..[new ]]]"),
        ("select orders.id from orders", "select [new ]]].id from [new ]]]"),
        // Others with the name, and longer ones.
        ("from sales.orders, other.dbo.orders, far.shop.dbo.orders", "from sales.orders, other.dbo.orders, far.shop.dbo.orders"),
        ("from orders_old, @orders, #orders, [my orders]", "from orders_old, @orders, #orders, [my orders]"),
        ("-- orders\n/* dbo.orders */ print 'reorders'", "-- orders\n/* dbo.orders */ print 'reorders'"),
        ("print N'é🐘' update orders set a = 1", "print N'é🐘' update [new ]]] set a = 1"),
    ]) func theTableGetsTheOtherName(_ text: String, _ wanted: String) { #expect(renamed(text) == wanted) }

    @Test func whatCanMeanSomethingElseIsRefused() {
        #expect(renamed("exec('delete dbo.orders')") == nil)
        #expect(renamed(#"exec("delete orders")"#, quotesNames: false) == nil)
        #expect(renamed("update t set orders = 1", columns: ["id", "Orders"]) == nil)
        #expect(renamed("select dbo.id from dbo.dbo", table: "dbo") == nil)
        #expect(renamed("from Orders", isCaseSensitive: true) == "from Orders")
    }
}
