import DatabaseDriver
import Testing

/// What a draft says has changed, before any driver writes it.
@Suite struct TableDraftTests {
    private let table = CatalogObject(kind: .table, schema: "shop", name: "orders")
    private let description = TableDescription(
        columns: [.init(name: "id", type: "int", isNullable: false), .init(name: "parent", type: "int"), .init(name: "note", type: "text")],
        primaryKey: .init(name: "orders_pkey", columns: ["id"], definition: "PRIMARY KEY (id)"),
        uniqueConstraints: [.init(name: "one_note", columns: ["note"])],
        foreignKeys: [
            .init(name: "to_self", columns: ["parent"], referencedSchema: "shop", referencedTable: "orders", referencedColumns: ["id"]),
            .init(name: "to_other", columns: ["parent"], referencedSchema: "old", referencedTable: "orders", referencedColumns: ["id"]),
        ],
        indexes: [
            .init(name: "orders_pkey", parts: [.init(.column("id"))], isUnique: true, method: "btree", constraint: "orders_pkey"),
            .init(name: "one_note", parts: [.init(.column("note"))], isUnique: true, method: "btree", constraint: "one_note"),
            .init(name: "by_parent", parts: [.init(.column("parent"))], includedColumns: ["id"], method: "btree"),
        ])

    @Test func anUntouchedDraftChangesNothing() throws {
        let changes = try TableChanges(TableDraft(editing: table, description))
        #expect(changes.columns.changed.isEmpty && changes.columns.added.isEmpty && changes.columns.dropped.isEmpty)
        #expect(changes.indexes.changed.isEmpty && changes.indexes.dropped.isEmpty)
        #expect(!changes.isCommentChanged && changes.options.isEmpty)
    }

    /// The database renames it in keys and indexes by itself.
    @Test func aRenamedColumnIsTheOnlyChange() throws {
        var draft = TableDraft(editing: table, description)
        draft.renameColumn(at: 0, to: "number")
        #expect(draft.primaryKey?.value.columns == ["number"])
        #expect(draft.foreignKeys.map(\.value.referencedColumns) == [["number"], ["id"]])
        #expect(draft.indexes[2].value.includedColumns == ["number"])
        let changes = try TableChanges(draft)
        #expect(changes.columnNames == ["id": "number"])
        #expect(changes.columns.changed.count == 1 && changes.columns.changed[0].isRenamed)
        #expect(changes.primaryKey.changed.isEmpty && changes.foreignKeys.changed.isEmpty && changes.indexes.changed.isEmpty)
    }

    @Test func aPartTakenOutAndPutBackIsNew() throws {
        var draft = TableDraft(editing: table, description)
        draft.uniqueConstraints = [.init(.init(name: "one_note", columns: ["note", "id"]))]
        let changes = try TableChanges(draft)
        #expect(changes.uniqueConstraints.dropped.map(\.name) == ["one_note"])
        #expect(changes.uniqueConstraints.added.map(\.columns) == [["note", "id"]])
        // Its index goes with it.
        #expect(changes.indexes.dropped.isEmpty)
    }

    /// The database would drop the index with the column and say nothing.
    @Test func whatUsesADroppedColumnMustGoFirst() throws {
        var draft = TableDraft(editing: table, description)
        draft.columns.remove(at: 1)
        draft.foreignKeys = []
        let error = #expect(throws: DatabaseError.self) { try TableChanges(draft) }
        #expect(error?.message == "The index by_parent uses the column parent, which the table does not have.")
        draft.indexes.removeLast()
        #expect(try TableChanges(draft).columns.dropped.map(\.name) == ["parent"])

        // A key's index asks nothing of its own.
        draft.columns.removeLast()
        #expect(throws: DatabaseError.self) { try TableChanges(draft) }
        draft.uniqueConstraints = []
        #expect(try TableChanges(draft).uniqueConstraints.dropped.map(\.name) == ["one_note"])
    }

    @Test func aColumnOfThePrimaryKeyIsNeverNull() throws {
        var draft = TableDraft(editing: table, description)
        draft.primaryKey?.value.columns = ["id", "note"]
        let changes = try TableChanges(draft)
        #expect(changes.columns.changed.map(\.new.name) == ["note"])
        #expect(changes.columns.changed.first?.new.isNullable == false)
    }

    @Test func namesThatTradePlacesGoByWayOfAThird() {
        let chain = TableChanges.renames([("a", "b"), ("b", "c")])
        #expect(chain.map(\.old) == ["b", "a"] && chain.map(\.new) == ["c", "b"])
        var names = ["a": 1, "b": 2]
        // To a server that ignores case, `Name` is taken until `name` is gone.
        let cased = TableChanges.renames([("title", "Name"), ("name", "old")], ignoringCase: true)
        #expect(cased.map(\.new) == ["old", "Name"])
        #expect(TableChanges.renames([("name", "Name")], ignoringCase: true).map(\.new) == ["Name"])
        for step in TableChanges.renames([("a", "b"), ("b", "a")]) {
            #expect(names[step.new] == nil)
            names[step.new] = names.removeValue(forKey: step.old)
        }
        #expect(names == ["b": 1, "a": 2])
    }

    @Test func aScriptIsATransactionOnlyWhereThatHolds() {
        #expect(TableScript(statements: ["A", "B"], isAtomic: true).sql == "BEGIN;\nA;\nB;\nCOMMIT;\n")
        #expect(TableScript(statements: ["A", "B"], isAtomic: false).sql == "A;\nB;\n")
        #expect(TableScript(statements: [], isAtomic: true).sql.isEmpty)
    }
}
