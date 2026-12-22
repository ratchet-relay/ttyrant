import DatabaseDriver
import Testing

@Suite struct TableDesignTests {
    private let table = CatalogObject(kind: .table, schema: "shop", name: "orders")
    private let description = TableDescription(
        columns: [
            .init(name: "id", type: "int", isNullable: false), .init(name: "line", type: "int", isNullable: false),
            .init(name: "parent", type: "int"), .init(name: "note", type: "text"),
        ],
        primaryKey: .init(name: "orders_pkey", columns: ["id", "line"]),
        uniqueConstraints: [.init(name: "one_note", columns: ["note"]), .init(name: "one_parent", columns: ["parent"])],
        checks: [.init(name: "short", expression: "length(note) < 9"), .init(name: "other", expression: "footnote > 0")],
        foreignKeys: [
            .init(name: "to_self", columns: ["parent", "line"], referencedTable: "orders", referencedColumns: ["id", "line"])
        ],
        indexes: [
            .init(name: "orders_pkey", parts: [.init(.column("id")), .init(.column("line"))], method: "btree", constraint: "orders_pkey"),
            .init(name: "one_note", parts: [.init(.column("note"))], method: "btree", constraint: "one_note"),
            .init(
                name: "one_parent", parts: [.init(.column("parent"))], includedColumns: ["note"], method: "btree",
                constraint: "one_parent"),
            .init(name: "by_note", parts: [.init(.column("parent")), .init(.column("note"))], method: "btree"),
            .init(name: "lower_note", parts: [.init(.expression("lower(note)"))], method: "btree"),
        ])

    private var design: TableDesign { TableDesign(editing: table, description) }

    @Test func anUntouchedDesignIsTheTable() throws {
        #expect(!design.isEdited && design.warnings.isEmpty)
        #expect(try design.draft() == TableDraft(editing: table, description))
    }

    /// Half typed, a name can be another column's; only the end counts.
    @Test func namesCanTradePlaces() throws {
        var design = design
        design[0]?.name = "line"
        #expect(design.problem == "Two columns are called line.")
        #expect(throws: DatabaseError.self) { try design.draft() }
        design[1]?.name = "id"
        let draft = try design.draft()
        #expect(draft.columns.map(\.value.name) == ["line", "id", "parent", "note"])
        #expect(draft.primaryKey?.value.columns == ["line", "id"])
        let changes = try TableChanges(draft)
        #expect(changes.primaryKey.changed.isEmpty && changes.indexes.changed.isEmpty && changes.foreignKeys.changed.isEmpty)
        design[0]?.name = "id"
        design[1]?.name = "line"
        #expect(!design.isEdited)
    }

    @Test func whatUsesADroppedColumnGoesToo() throws {
        var design = design
        design.drop(3)
        let draft = try design.draft()
        #expect(draft.uniqueConstraints.isEmpty)
        #expect(!draft.indexes.map(\.value.name).contains("by_note"))
        #expect(draft.foreignKeys.count == 1 && draft.primaryKey != nil)
        _ = try TableChanges(draft)
        #expect(
            design.warnings == [
                "The unique constraint one_note is dropped with its column.",
                "The unique constraint one_parent is dropped with its column.",
                "The index by_note is dropped with its column.",
                "The check short mentions note: the database may drop it too.",
                "The index lower_note mentions note: the database may drop it too.",
            ])
        design.keep(3)
        #expect(!design.isEdited && design.warnings.isEmpty)
    }

    @Test func aKeyGoesWholeAndComesBack() throws {
        var design = design
        design.drop(0)
        #expect(design.key.isEmpty)
        #expect(design.warnings.prefix(2) == ["The primary key is dropped, and the table is left without one.", "The foreign key to_self is dropped with its column."])
        #expect(try design.draft().primaryKey == nil)
        // One made since stays.
        var other = design
        other.setInKey(2, true)
        other.keep(0)
        #expect(other.key == [2])
        design.keep(0)
        #expect(!design.isEdited)
        // Taken apart and put together in another order, it is changed, not new.
        design.setInKey(0, false)
        design.setInKey(0, true)
        let key = try design.draft().primaryKey
        #expect(key?.original?.name == "orders_pkey" && key?.value.columns == ["line", "id"])
    }

    /// Taken out of the key first, a column can go and leave the rest of it.
    @Test func aKeyTheUserChoseStays() throws {
        var design = design
        design.setInKey(1, false)
        design.drop(1)
        #expect(design.key == [0])
        let key = try design.draft().primaryKey
        #expect(key?.original?.columns == ["id", "line"] && key?.value.columns == ["id"])
        // Kept again, it does not go back in by itself.
        design.keep(1)
        #expect(design.key == [0])
    }

    @Test func aKeyTheUserTookAwayStaysAway() throws {
        var design = design
        design.setInKey(0, false)
        design.setInKey(1, false)
        design.drop(3)
        design.keep(3)
        design.drop(0)
        design.keep(0)
        #expect(design.key.isEmpty)
    }

    @Test func aKeyComesBackOnlyWhole() {
        var design = design
        design.drop(0)
        design.drop(1)
        design.keep(0)
        #expect(design.key.isEmpty)
        design.keep(1)
        #expect(!design.isEdited)
    }

    @Test func aNewTableSaysWhatIsMissing() throws {
        var design = TableDesign(creating: CatalogObject(kind: .table, name: ""))
        #expect(!design.isEdited && design.problem == "The table needs a name.")
        design.table.name = "t"
        #expect(design.isEdited && design.problem == "Add a column first.")
        let id = design.addColumn()
        #expect(design.problem == "A column has no name.")
        design[id]?.name = "a"
        #expect(design.problem == "The column a needs a type.")
        design[id]?.type = "int"
        design[id]?.generation = .expression(" ", isStored: true)
        #expect(design.problem == "The computed column a needs an expression.")
        design[id]?.generation = nil
        design.setInKey(id, true)
        #expect(try design.draft().primaryKey?.value.columns == ["a"])
        design.drop(id)
        #expect(design.rows.isEmpty && design.key.isEmpty)
        #expect(design.addColumn() != id)
    }
}
