@testable import DatabaseDriver
import Testing

@Suite struct EditableQueryTests {
    private let postgres = SQLDialect(
        keywords: ["select"], hasDollarQuotedStrings: true, blockCommentsNest: true, foldsBareNames: true)
    private let mysql = SQLDialect(
        keywords: ["select"], identifierQuotes: [.init("`", "`")], stringQuotes: ["'", "\""],
        stringsUseBackslashEscapes: true, lineCommentStarts: ["--", "#"])

    private func table(_ sql: String, _ dialect: SQLDialect? = nil) -> [String]? {
        try? EditableQuery.table(in: sql, dialect: dialect ?? postgres)
    }

    private func reason(_ sql: String, _ dialect: SQLDialect? = nil) -> String? {
        do {
            _ = try EditableQuery.table(in: sql, dialect: dialect ?? postgres)
            return nil
        } catch {
            return (error as? EditableQuery.Refusal)?.reason
        }
    }

    @Test(arguments: [
        "select * from users", "SELECT id FROM users;", "select id from only users u", "select id from users as u where u.id in (1, 2);;",
        "select id, (select max(x) from other o join third t on true) from users",
        "select id from users where id in (select id from a join b using (id) group by id)",
        "select a is distinct from b, a is not distinct from b from users",
        "select extract(year from made) from users order by id limit 5 offset 2",
        "select id as union, users.group from users where users.having > 1", "select id from users for update",
        "select id -- from a join b\n /* , c */ from users where name = ' union ' and x = $$ join $$",
        "select upper(name), coalesce(a, 'b') from users fetch first 5 rows only",
    ])
    func aPlainQueryOfOneTableIsRead(_ sql: String) {
        #expect(table(sql) == ["users"])
    }

    private let transact = SQLDialect(
        keywords: ["select"], identifierQuotes: [.init("[", "]"), .init("\"", "\"")], batchSeparator: "go", nameMarks: ["@", "#"])

    @Test(arguments: [
        "select * from users", "select top (5) with ties * from users u with (nolock, index (a)) where a is distinct from b order by id",
        "select id from users order by id offset 5 rows fetch next 5 rows only", "select a# from users as u option (recompile);",
        "select id, (select max(x) from other) as [update] from users where users.[select] = 1",
    ])
    func aPlainQueryOfSQLServerIsRead(_ sql: String) {
        #expect(table(sql, transact) == ["users"])
    }

    /// It takes a statement after another with nothing between them: the rows would be taken for those of the first.
    @Test(arguments: [
        "select id from a where x = 1 select id from b", "select id from a select id from b", "select id from a commit", "select 1 select id from a",
        "select id from a where x = 1 exec p", "select id from a where x = 1 fetch next from c", "select id from a order by id fetch c",
        "select id from a where x = 1 disable trigger t on a", "select id from a where x = 1 update b set y = 1",
    ])
    func twoStatementsOfSQLServerAreRefused(_ sql: String) {
        #expect(reason(sql, transact) == "the query is not a plain SELECT from one table")
    }

    @Test func whatOnlySQLServerReadsFromIsRefused() {
        #expect(table("select * from sales..[or]]ders]", transact) == ["sales", "", "or]ders"])
        #expect(reason("select * from #t", transact) == "“#t” is a temporary table")
        #expect(reason("select * from @t", transact) == "“@t” is a variable")
        #expect(reason("select * from t for system_time all", transact) == "the query reads the table's history")
        #expect(reason("select * from t outer apply f(t.id)", transact) == "the query joins tables")
        #expect(reason("select count_big(*) from t", transact) == "the query combines rows")
    }

    @Test func namesAreReadWithoutTheirQuotes() {
        #expect(table("select * from public.\"Odd \"\"name\" t") == ["public", "Odd \"name"])
        #expect(table("select * from \"join\"") == ["join"])
        #expect(table("select * from `db`.`from``x` use index (a, b) where a = \"x\"", mysql) == ["db", "from`x"])
        #expect(table("select * from t partition (p0) as x force index for order by (i) order by id", mysql) == ["t"])
    }

    @Test(arguments: [
        "select * from a, b", "select * from a x, b", "select * from a join b using (id)", "select x.id, y.a from t x join t y on true",
        "select * from a natural join b", "select * from a x left join b on true", "select * from a cross join b",
    ])
    func joinsAreRefused(_ sql: String) {
        #expect(reason(sql) == "the query joins tables")
    }

    @Test(arguments: [
        "select distinct id from t", "select distinct on (id) id from t", "select id from t group by id", "select count(*) from t",
        "select id, coalesce(max(a), 0) from t", "select id from t union all select id from t",
        "select id from t where true union select 1", "select id from t having true", "select id from t order by id intersect select 1",
    ])
    func rowsThatAreCombinedAreRefused(_ sql: String) {
        #expect(reason(sql) == "the query combines rows")
    }

    @Test(arguments: [
        "with s as (select 1) select * from s", "select * from (select * from t) s", "select * from f(1)", "select * from lateral f(1)",
        "insert into t values (1) returning *", "update t set a = 1 returning *", "delete from t returning id", "table t", "call p()",
        "select 1", "", "select * into b from t", "select id, row_number() over (order by id) from t", "(select * from t)",
        "select * from t; delete from t", "select * from t a b", "select * from a.b.c.d", "select * from", "select * from 'x'",
    ])
    func whatIsNotCertainIsRefused(_ sql: String) {
        #expect(reason(sql) != nil)
    }

    @Test func aFunctionThatRepeatsRowsIsRefused() {
        #expect(reason("select id, unnest(tags) from t") == "the query can show a row more than once")
        #expect(table("select id, (select count(*) from unnest(tags)) from t") == ["t"])
    }

    /// MySQL runs what is in such a comment.
    @Test func aCommentThatRunsIsRefused() {
        #expect(reason("select * from t /*! join u */", mysql) != nil)
        #expect(reason("select sql_calc_found_rows * from t", mysql) != nil)
    }
}

@Suite struct EditableRowsTests {
    private let table = CatalogObject(kind: .table, name: "users")

    private func editability(_ description: TableDescription, _ names: [String?]) -> RowEditability {
        EditableRows.editability(of: table, description, names: names, keyProblem: { $0 == "real" ? "is rounded" : nil })
    }

    private func key(_ editability: RowEditability) -> [Int]? {
        if case .editable(let rows) = editability { rows.key } else { nil }
    }

    @Test func theKeyHasToBeInTheResult() {
        let description = TableDescription(
            columns: [
                .init(name: "a", type: "integer", isNullable: false), .init(name: "b", type: "integer", isNullable: false),
                .init(name: "email", type: "text", isNullable: false), .init(name: "nick", type: "text"),
            ],
            primaryKey: .init(name: "pk", columns: ["a", "b"]),
            uniqueConstraints: [.init(name: "n", columns: ["nick"]), .init(name: "e", columns: ["email"])])
        #expect(key(editability(description, ["nick", "b", nil, "a"])) == [3, 1])
        // Another key serves as well, unless it can be NULL.
        #expect(key(editability(description, ["email", "nick"])) == [0])
        #expect(editability(description, ["nick"]) == .readOnly("add “a” and “b” to the query to edit these rows"))
        #expect(editability(description, ["nick", "a"]) == .readOnly("add “b” to the query to edit these rows"))
    }

    @Test func onlyAWholeUniqueIndexIsAKey() {
        func made(_ index: TableDescription.Index) -> RowEditability {
            editability(
                TableDescription(
                    columns: [.init(name: "a", type: "integer", isNullable: false), .init(name: "r", type: "real", isNullable: false)],
                    indexes: [index]), ["a", "r"])
        }
        let none = RowEditability.readOnly("“users” has no primary key or non-null unique key")
        #expect(key(made(.init(name: "i", parts: [.init(.column("a"))], isUnique: true, method: "btree"))) == [0])
        #expect(made(.init(name: "i", parts: [.init(.column("a"))], method: "btree")) == none)
        #expect(made(.init(name: "i", parts: [.init(.column("a"))], isUnique: true, method: "btree", predicate: "a > 1")) == none)
        #expect(made(.init(name: "i", parts: [.init(.expression("abs(a)"))], isUnique: true, method: "btree")) == none)
        #expect(made(.init(name: "i", parts: [.init(.column("a"))], isUnique: true, method: "btree", isInUse: false)) == none)
        #expect(
            made(.init(name: "i", parts: [.init(.column("r"))], isUnique: true, method: "btree"))
                == .readOnly("the key of “users” is rounded"))
    }

    @Test func aColumnSaysWhyItTakesNoValue() throws {
        let description = TableDescription(
            columns: [
                .init(name: "id", type: "integer", isNullable: false, generation: .identity(always: true)),
                .init(name: "sum", type: "integer", generation: .expression("1", isStored: true)),
                .init(name: "must", type: "text", isNullable: false),
                .init(name: "may", type: "text", isNullable: false, defaultValue: "'x'"),
            ], primaryKey: .init(name: "pk", columns: ["id"]))
        guard case .editable(let rows) = editability(description, ["id", "sum", "may", "may", nil]) else {
            Issue.record("not editable")
            return
        }
        #expect(rows.columns.map { $0.map { $0.readOnlyReason == nil } } == [false, false, true, false, nil])
        #expect(rows.missingFromNewRows == ["must"])
    }

    @Test func aColumnTheServerNumbersIsKnown() throws {
        let description = TableDescription(
            columns: [
                .init(name: "id", type: "integer", isNullable: false, defaultValue: "nextval('public.users_id_seq'::regclass)"),
                .init(name: "auto", type: "integer", isNullable: false, generation: .autoIncrement),
                .init(name: "plain", type: "integer", defaultValue: "1"),
            ], primaryKey: .init(name: "pk", columns: ["id"]))
        guard case .editable(let rows) = editability(description, ["id", "auto", "plain"]) else {
            Issue.record("not editable")
            return
        }
        #expect(rows.columns.map { $0?.isNumbered } == [true, true, false])
    }

    @Test func onlyAShownKeyToTheTableItselfOrdersItsRows() {
        func places(_ key: TableDescription.ForeignKey, _ names: [String?], folds: Bool = false) -> [EditableRows.OwnReference]? {
            let description = TableDescription(
                columns: ["id", "a", "b"].map { .init(name: $0, type: "integer", isNullable: false) },
                primaryKey: .init(name: "pk", columns: ["id"]), foreignKeys: [key])
            let table = CatalogObject(kind: .table, schema: "s", name: "users")
            let made = EditableRows.editability(of: table, description, names: names, foldsNames: folds, keyProblem: { _ in nil })
            return if case .editable(let rows) = made { rows.ownReferences } else { nil }
        }
        func key(_ schema: String?, _ table: String) -> TableDescription.ForeignKey {
            .init(name: "f", columns: ["a", "b"], referencedSchema: schema, referencedTable: table, referencedColumns: ["b", "id"])
        }
        let all = ["b", nil, "id", "a"]
        #expect(places(key("s", "users"), all) == [.init(columns: [3, 0], referenced: [0, 2])])
        #expect(places(key(nil, "users"), all)?.count == 1)
        #expect(places(key("s", "users"), ["id", "a"]) == [])
        #expect(places(key("other", "users"), all) == [])
        #expect(places(key("s", "others"), all) == [])
        #expect(places(key("S", "Users"), all) == [])
        #expect(places(key("S", "Users"), all, folds: true)?.count == 1)
    }
}

/// The statements, and the order they are saved in, with no server.
@Suite struct RowSyntaxTests {
    private let rows = EditableRows(
        table: CatalogObject(kind: .table, name: "t"),
        columns: [.init(name: "id", type: "text"), .init(name: "a", type: "text"), nil], key: [0])
    private let syntax = RowSyntax(
        name: { $0 }, rowOfDefaults: "DEFAULT VALUES", returnsRows: false,
        lock: { "SELECT \($0) FROM \($1) WHERE \($2)" }, literal: { text, _, _ in "'\(text)'" })

    /// A table of one row, which keeps what it was told to run.
    private final class Writer: RowWriter {
        var row: [String?]
        var log: [String] = []
        init(_ row: [String?]) { self.row = row }
        func begin() throws -> Bool { true }
        func read(_ sql: String) throws -> [[String?]] { [row] }
        func write(_ statement: RowScript.Statement, in rows: EditableRows) throws -> [String?]? {
            log.append(statement.sql)
            return ["new"]
        }
        func commit() throws { log.append("commit") }
        func keep() throws {}
        func undo(isOurs: Bool) -> Bool {
            log.append("undo")
            return true
        }
        func checkCanceled() throws {}
    }

    private let composed = "\u{E9}", decomposed = "e\u{301}"

    @Test func anAccentWrittenAnotherWayIsAChange() throws {
        #expect(composed == decomposed)
        let script = try syntax.script(for: [.update(row: ["1", composed, nil], values: [.init(1, decomposed)])], in: rows, session: [])
        #expect(script.statements.count == 1)

        let writer = Writer(["1", decomposed])
        let error = #expect(throws: RowSaveError.self) { try writer.save(script) }
        #expect(error?.change == 0 && writer.log == ["undo"])
        writer.row = ["1", composed]
        #expect(try writer.save(script).keys == [["new"]])
    }

    @Test func aRowPutBackToWhatItWasKeepsItsKey() throws {
        let script = try syntax.script(for: [.update(row: ["1", "a", nil], values: [.init(1, "a")])], in: rows, session: [])
        let writer = Writer([])
        #expect(try writer.save(script).keys == [["1"]])
        #expect(script.statements.isEmpty && writer.log.isEmpty)
    }

    @Test func oneRowIsNotChangedInTwoPlaces() throws {
        let row = ["1", "a", nil]
        for changes: [RowChange] in [
            [.update(row: row, values: [.init(1, "b")]), .update(row: row, values: [.init(1, "c")])],
            [.delete(row: row), .delete(row: row)], [.delete(row: row), .update(row: row, values: [.init(1, "b")])],
        ] {
            let error = #expect(throws: RowSaveError.self) { try syntax.script(for: changes, in: rows, session: []) }
            #expect(error?.change == 1)
        }
    }

    /// The ids of `rows`, each an id and what its two columns refer to, in
    /// the order they are deleted in. `onDelete` is the first column's rule.
    private func order(_ rows: [[String?]], _ onDelete: String = "NO ACTION") throws -> [String?] {
        var table = EditableRows(
            table: CatalogObject(kind: .table, name: "t"),
            columns: ["id", "a", "b"].map { .init(name: $0, type: "text") }, key: [0])
        table.ownReferences = [
            .init(columns: [1], referenced: [0], onDelete: onDelete), .init(columns: [2], referenced: [0])]
        return try syntax.script(for: rows.map { .delete(row: $0) }, in: table, session: []).statements.map { rows[$0.change][0] }
    }

    @Test func childrenAreDeletedBeforeTheirParents() throws {
        #expect(try order([["1", nil, nil], ["2", "1", nil], ["3", "2", nil]]) == ["3", "2", "1"])
        #expect(try order([["1", nil, nil], ["2", nil, nil], ["3", "1", "2"]]) == ["3", "1", "2"])
        // By either column, the children in the order they were staged in.
        #expect(try order([["1", nil, nil], ["2", nil, "1"], ["3", "1", nil]]) == ["2", "3", "1"])
        // Nothing is moved that need not be.
        #expect(try order([["9", nil, nil], ["3", "1", nil], ["7", "8", nil], ["1", nil, nil]]) == ["9", "3", "7", "1"])
    }

    @Test func rowsInACircleStayAsTheyAre() throws {
        #expect(try order([["1", "1", nil], ["2", nil, nil]]) == ["1", "2"])
        #expect(try order([["1", "2", nil], ["5", nil, nil], ["2", "1", nil]]) == ["1", "5", "2"])
        // Those around the circle still have an order: 3 refers to it, and it to 4.
        #expect(try order([["4", nil, nil], ["1", "2", "4"], ["2", "1", nil], ["3", "2", nil]]) == ["1", "4", "3", "2"])
    }

    @Test func aKeyThatCascadesHoldsNothingUp() throws {
        // 2 falls with 1, and stays after it. 3 keeps 2 there, so it goes before both.
        #expect(try order([["1", nil, nil], ["2", "1", nil]], "CASCADE") == ["1", "2"])
        #expect(try order([["1", nil, nil], ["2", "1", nil], ["3", nil, "2"]], "CASCADE") == ["3", "1", "2"])
        // Not when it falls with 1 as well.
        #expect(try order([["1", nil, nil], ["2", "1", nil], ["3", "1", "2"]], "CASCADE") == ["1", "3", "2"])
        // 1 and 2 keep each other there, but 2 falls with 1.
        #expect(try order([["2", "1", nil], ["1", nil, "2"]], "CASCADE") == ["1", "2"])
    }

    @Test func aRowThatWouldOnlyBeChangedGivesWayInACircle() throws {
        #expect(try order([["1", nil, nil], ["2", "1", nil]], "SET NULL") == ["2", "1"])
        #expect(try order([["2", "1", nil], ["1", nil, "2"]], "SET NULL") == ["1", "2"])
        #expect(try order([["p", nil, nil], ["x", nil, "y"], ["y", "p", "z"], ["z", "x", nil]], "SET NULL") == ["x", "y", "p", "z"])
    }

    @Test func aLongChainIsPutInOrder() throws {
        let count = 50_000
        let rows = (0..<count).map { [String($0), $0 == 0 ? nil : String($0 - 1), nil] }
        #expect(try order(rows) == rows.reversed().map { $0[0] })
    }

    @Test func anotherSessionsRowsAreRefused() {
        #expect(throws: RowSaveError.self) { try syntax.script(for: [], in: rows, session: ["other"]) }
    }
}
