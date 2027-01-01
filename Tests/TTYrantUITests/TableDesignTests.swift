import AppKit
import DatabaseDriver
import Foundation
import MySQLDriver
import os
import PostgresDriver
import SQLServerDriver
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

private struct ServerDriver: DatabaseDriver {
    struct State {
        var table: TableDescription? = TableDescription(columns: [
            .init(name: "id", type: "int", isNullable: false), .init(name: "note", type: "text"),
        ])
        var ran: [String] = []
        var described = 0
        var catalog: [CatalogNode] = []
        /// What other tables are made of, by name.
        var others: [String: TableDescription] = [:]
        var open = 0
        var failure: DatabaseError?
        /// What the table is once statements ran, when not the usual.
        var next: TableDescription?
        /// What the connection says of a new table.
        var warning: String?
        /// Statements wait until they are canceled.
        var waits = false
    }
    var id = "server"
    let name = "Server"
    var dialect = SQLDialect(keywords: [])
    let connectionFields: [ConnectionField] = []
    let databaseField: String? = "db"
    var hasSchemas = true
    var isAtomic = true
    var capabilities = DriverCapabilities(canDesignTables: true)
    let state = OSAllocatedUnfairLock(initialState: State())

    /// Another driver to write the statements, where what they say matters.
    var scripts: (any DatabaseDriver)?
    func script(for draft: TableDraft) throws -> TableScript {
        try scripts?.script(for: draft) ?? TableScript(statements: ["one", "two"], isAtomic: isAtomic)
    }
    func template(creatingTrigger name: String, on table: String) -> String {
        (scripts ?? MySQLDriver()).template(creatingTrigger: name, on: table)
    }
    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        state.withLock { $0.open += 1 }
        return Connection(state: state)
    }

    struct Connection: DatabaseConnection {
        let summary = "Server"
        let state: OSAllocatedUnfairLock<State>
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            while state.withLock({ $0.waits }) { try? await Task.sleep(for: .milliseconds(5)) }
            return try state.withLock {
                if let failure = $0.failure { throw failure }
                $0.ran.append(sql)
                $0.table = $0.next ?? TableDescription(columns: [.init(name: "made", type: "int")])
                return []
            }
        }
        func cancel() {
            state.withLock {
                $0.waits = false
                $0.failure = $0.failure ?? DatabaseError(kind: .canceled, message: "stopped")
            }
        }
        func catalog() async throws -> [CatalogNode] { state.withLock { $0.catalog } }
        func describe(_ table: CatalogObject) async throws -> TableDescription {
            try state.withLock {
                if let other = $0.others[table.name] { return other }
                $0.described += 1
                guard let table = $0.table else { throw DatabaseError(kind: .query, message: "There is no table.") }
                return table
            }
        }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func columnChoices() async throws -> ColumnChoices {
            ColumnChoices(
                collations: [.init(name: "C", sql: "pg_catalog.\"C\""), .init(name: "de_DE", sql: "pg_catalog.\"de_DE\"")],
                computesOnRead: false,
                tableOptions: [
                    .init(id: "charset", label: "Character Set", values: [.init("latin1", sets: ["collation": "latin1_swedish_ci"])]),
                    .init(id: "collation", label: "Collation", values: [.init("utf8mb4_bin", sets: ["charset": "utf8mb4"])]),
                ])
        }
        func warning(creating table: CatalogObject) async throws -> String? { state.withLock { $0.warning.map { "\(table): \($0)" } } }
        func close() async { state.withLock { $0.open -= 1 } }
    }
}

@MainActor
@Suite final class TableDesignTabTests {
    /// Stores a tab only holds weakly.
    private var kept: [ConnectionStore] = []

    private func waitFor(_ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    private func store(_ driver: ServerDriver) -> ConnectionStore {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: [:]))
        return store
    }

    /// A tab that has read `orders` and had a column renamed, and its review.
    private func review(_ driver: ServerDriver, _ store: ConnectionStore) async throws -> (TableDesignModel, TableDesignReview) {
        let model = TableDesignModel(place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), store: store)
        #expect(model.phase == .waiting && driver.state.withLock { $0.described } == 0)
        model.loadIfNeeded()
        await waitFor { model.phase == .ready }
        #expect(!model.canReview)
        model.edit { $0[1]?.name = "remark" }
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        #expect(driver.state.withLock { $0.ran }.isEmpty)
        return (model, try #require(shown))
    }

    @Test func nothingRunsBeforeTheReviewSaysSo() async throws {
        let driver = ServerDriver()
        let store = store(driver)
        let (model, review) = try await review(driver, store)
        var closed = 0
        review.onClose = { closed += 1 }
        review.run()
        review.run()
        await waitFor { model.design.rows.map(\.column.name) == ["made"] }
        #expect(driver.state.withLock { $0.ran } == ["BEGIN;\none;\ntwo;\nCOMMIT;\n"])
        #expect(closed == 1 && !model.isEdited && model.phase == .ready)
        await waitFor { driver.state.withLock { $0.open } == 0 }
    }

    @Test func aTableChangedMeanwhileIsLeftAlone() async throws {
        let driver = ServerDriver()
        let store = store(driver)
        let (model, review) = try await review(driver, store)
        driver.state.withLock { $0.table?.columns.append(.init(name: "theirs", type: "int")) }
        review.run()
        await waitFor { review.failure != nil }
        #expect(review.failure?.contains("changed after this tab read it") == true && review.phase == .asking)
        #expect(driver.state.withLock { $0.ran }.isEmpty && model.isEdited)
        await waitFor { driver.state.withLock { $0.open } == 0 }
    }

    @Test func afterARefusalTheEditsStay() async throws {
        let driver = ServerDriver()
        let store = store(driver)
        let (model, review) = try await review(driver, store)
        driver.state.withLock { $0.failure = DatabaseError(kind: .query, message: "no", resultsBefore: [QueryResult(), QueryResult()]) }
        review.run()
        await waitFor { review.failure == "no" }
        #expect(review.phase == .asking && model.canReview && !model.isHalfApplied)
    }

    @Test func halfAppliedItMustBeReadAgain() async throws {
        let driver = ServerDriver(isAtomic: false)
        let store = store(driver)
        let (model, review) = try await review(driver, store)
        driver.state.withLock { $0.failure = DatabaseError(kind: .query, message: "no", resultsBefore: [QueryResult()]) }
        review.run()
        await waitFor { review.phase == .halfApplied }
        #expect(review.failure == "no\n1 of 2 statements ran and cannot be taken back.")
        #expect(model.isHalfApplied && !model.canReview)
        model.confirm = { _, _ in false }
        model.reload()
        #expect(model.isHalfApplied && model.isEdited)
        model.confirm = { _, _ in true }
        model.reload()
        await waitFor { model.phase == .ready }
        #expect(!model.isHalfApplied && !model.isEdited)
    }

    @Test func theFirstStatementRefusedChangesNothing() async throws {
        let driver = ServerDriver(isAtomic: false)
        let store = store(driver)
        let (model, review) = try await review(driver, store)
        driver.state.withLock { $0.failure = DatabaseError(kind: .query, message: "no") }
        review.run()
        await waitFor { review.failure == "no" }
        #expect(review.phase == .asking && model.canReview)
    }

    @Test func stoppingWaitsForTheDatabase() async throws {
        let driver = ServerDriver()
        let store = store(driver)
        let (model, review) = try await review(driver, store)
        var closed = 0
        review.onClose = { closed += 1 }
        driver.state.withLock { $0.waits = true }
        review.run()
        await waitFor { review.phase == .running }
        review.cancel()
        #expect(review.phase == .stopping && closed == 0)
        await waitFor { closed == 1 }
        #expect(model.isEdited && driver.state.withLock { $0.ran }.isEmpty)
    }

    @Test func aNewTableBecomesTheOneMade() async throws {
        let driver = ServerDriver()
        let store = store(driver)
        let pane = TableDesignPane(place: TablePlace(connection: "s", database: "app"), connections: store, appearance: Appearance())
        #expect(pane.title == "New table" && pane.savedSettings == ["connection": "s", "database": "app"])
        pane.viewDidAttach()
        let model = pane.model
        #expect(model.phase == .ready && !model.isEdited)
        model.edit { $0.table.name = "fresh" }
        #expect(pane.title == "• fresh")
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        #expect(shown == nil && model.problem == "Add a column first.")
        model.addColumn()
        let id = try #require(model.selected)
        model.edit { $0[id] = .init(name: "a", type: "int") }
        model.review()
        try #require(shown).run()
        await waitFor { model.phase == .ready && !model.isNew }
        #expect(pane.title == "fresh" && driver.state.withLock { $0.described } == 1)

        // Saved, it comes back on its table and reads it only when looked at.
        let settings = try #require(pane.savedSettings)
        #expect(settings["table"] == "fresh")
        let restored = try #require(TableDesignPane(settings: settings, connections: store, appearance: Appearance()))
        #expect(restored.model.place == model.place && restored.model.phase == .waiting)
        restored.viewDidAttach()
        await waitFor { restored.model.phase == .ready }
        #expect(TableDesignPane(settings: [:], connections: store, appearance: Appearance()) == nil)
    }

    @Test func aNewTableAsksAboutAWarningAndAChangedOneDoesNot() async throws {
        let driver = ServerDriver()
        driver.state.withLock { $0.warning = "reader@% reads it." }
        let store = store(driver)
        let (changed, change) = try await review(driver, store)
        change.confirm = { _, _ in
            Issue.record("asked")
            return false
        }
        change.run()
        await waitFor { changed.phase == .ready && !changed.isEdited }
        driver.state.withLock { $0.ran = [] }

        let model = TableDesignModel(place: TablePlace(connection: "s", database: "app", schema: "shop"), store: store)
        model.loadIfNeeded()
        model.edit { $0.table.name = "fresh" }
        model.addColumn()
        let id = try #require(model.selected)
        model.edit { $0[id] = .init(name: "a", type: "int") }
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        let review = try #require(shown)
        var (asked, closed) = ([String](), 0)
        review.onClose = { closed += 1 }
        review.confirm = {
            asked.append("\($0) \($1)")
            // No, then yes.
            return asked.count > 1
        }
        review.run()
        await waitFor { asked.count == 1 && review.phase == .asking }
        let table = CatalogObject(kind: .table, schema: "shop", name: "fresh")
        #expect(asked == ["Create “fresh”? \(table): reader@% reads it."])
        #expect(driver.state.withLock { $0.ran }.isEmpty && closed == 0 && review.failure == nil && model.isNew)
        review.run()
        await waitFor { model.phase == .ready && !model.isNew }
        #expect(asked.count == 2 && closed == 1 && driver.state.withLock { $0.ran }.count == 1)
    }

    @Test func aTableThatIsGoneSaysSo() async {
        let driver = ServerDriver()
        driver.state.withLock { $0.table = nil }
        let store = store(driver)
        let model = TableDesignModel(place: TablePlace(connection: "s", table: "gone"), store: store)
        model.loadIfNeeded()
        await waitFor { model.phase == .failed("There is no table.") }
        #expect(!model.isEdited && !model.canReview)
    }

    @Test func aGeneratedColumnHasNoDefault() async {
        kept.append(store(ServerDriver()))
        let model = TableDesignModel(place: TablePlace(connection: "s"), store: kept.last)
        model.edit { $0.addColumn(.init(name: "a", type: "int", defaultValue: "1")) }
        #expect(model.sources(0) == [.plain, .stored, .virtual])
        // What the server cannot do is not offered once that is known.
        model.loadIfNeeded()
        model.loadIfNeeded()
        await waitFor { model.sources(0) == [.plain, .stored] }
        model.source(0).wrappedValue = .stored
        model.expression(0).wrappedValue = "b * 2"
        model.source(0).wrappedValue = .virtual
        #expect(model.design[0]?.generation == .expression("b * 2", isStored: false) && model.design[0]?.defaultValue == nil)
        model.text(0, \.comment).wrappedValue = "x"
        model.text(0, \.comment).wrappedValue = ""
        #expect(model.design[0]?.comment == nil)
    }

    /// One tab for each table, which asks before its edits go, and comes
    /// back without them.
    @Test func aWindowKeepsOneTabForATable() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        let orders = CatalogObject(kind: .table, schema: "shop", name: "orders")
        controller.openDesign("gone", database: "app", of: orders)
        controller.newTab(directory: nil)
        controller.openDesign("gone", database: "app", of: orders)
        #expect(controller.layout.tabs.count == 3)
        controller.openDesign("gone", database: "other", of: orders)
        #expect(controller.layout.tabs.count == 4)

        controller.connectionsModel.onCreate("gone", "app", "shop", .view)
        #expect(controller.layout.tabs.count == 4)
        controller.connectionsModel.onDesignTable("gone", "app", orders)
        let pane = try #require(controller.activePane as? TableDesignPane)
        #expect(pane.model.place == TablePlace(connection: "gone", database: "app", schema: "shop", table: "orders"))

        let saved = try #require(controller.snapshot(logging: false))
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(saved))
        #expect((copy.activePane as? TableDesignPane)?.model.place == pane.model.place)
    }

    @Test func closingAsksAboutUnappliedChanges() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        controller.openDesign(TablePlace(connection: "gone", database: "app"))
        let pane = try #require(controller.activePane as? TableDesignPane)
        #expect(controller.unappliedDesigns.isEmpty)
        pane.model.edit { $0.table.name = "fresh" }
        #expect(controller.unappliedDesigns == ["fresh"])
        // Save shows what is wrong; it does not reach for a query tab.
        controller.saveActiveQuery()

        var asked: [String] = []
        controller.queryPrompts.discardDesign = { asked.append($0); return false }
        controller.closeActivePane()
        #expect(asked == ["fresh"] && controller.layout.tabs.count == 2)
        controller.queryPrompts.discardDesign = { asked.append($0); return true }
        controller.closeActivePane()
        #expect(asked == ["fresh", "fresh"] && controller.layout.tabs.count == 1)
    }

    // MARK: The grid

    /// A tab in a window, on a table with Postgres's types.
    private func grid() async throws -> (pane: TableDesignPane, table: NSTableView, window: NSWindow) {
        let driver = ServerDriver(capabilities: PostgresDriver().capabilities)
        driver.state.withLock {
            $0.table = TableDescription(
                columns: [
                    .init(name: "id", type: "bigint", isNullable: false),
                    .init(name: "price", type: "numeric(10,2)", isNullable: false, defaultValue: "0"),
                    .init(name: "code", type: "character varying(20)", comment: "as printed"),
                    .init(name: "made", type: "timestamp with time zone"), .init(name: "note", type: "text"),
                ], primaryKey: .init(name: "k", columns: ["id"]))
        }
        kept.append(store(driver))
        let pane = TableDesignPane(
            place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), connections: kept.last,
            appearance: Appearance())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = pane.view
        pane.viewDidAttach()
        var table: NSTableView?
        await waitFor {
            pane.view.layoutSubtreeIfNeeded()
            table = find(pane.view)
            return table?.numberOfRows == 5
        }
        return (pane, try #require(table), window)
    }

    private func find(_ view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap(find).first
    }

    private func cell(_ table: NSTableView, _ row: Int, _ field: TableDesignField) -> TableDesignCell? {
        table.view(atColumn: TableDesignField.allCases.firstIndex(of: field)!, row: row, makeIfNecessary: true) as? TableDesignCell
    }

    private func texts(_ table: NSTableView, _ row: Int) -> [String] {
        [.name, .type, .length, .decimals, .defaultValue, .comment].map { cell(table, row, $0)?.textField?.stringValue ?? "?" }
    }

    @Test func theGridShowsTypesInParts() async throws {
        let (pane, table, window) = try await grid()
        defer { window.close() }
        #expect(texts(table, 0) == ["id", "bigint", "", "", "", ""])
        #expect(texts(table, 1) == ["price", "numeric", "10", "2", "0", ""])
        #expect(texts(table, 2) == ["code", "character varying", "20", "", "", "as printed"])
        #expect(texts(table, 3) == ["made", "timestamp with time zone", "", "", "", ""])
        #expect(cell(table, 0, .length)?.textField?.isEditable == false && cell(table, 2, .length)?.textField?.isEditable == true)
        #expect(cell(table, 0, .key)?.button?.title == "1" && cell(table, 0, .notNull)?.button?.isEnabled == false)
        #expect(cell(table, 2, .notNull)?.button?.state == .off)
        #expect(!pane.model.isEdited)
    }

    @Test func typingTabbingAndEscape() async throws {
        let (pane, table, window) = try await grid()
        defer { window.close() }
        let grid = try #require(table.delegate as? TableDesignGrid)
        func type(_ text: String) throws {
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        func press(_ command: Selector) { window.firstResponder?.doCommand(by: command) }

        grid.edit(2, .name)
        #expect(pane.model.selected == 2)
        try type("sku")
        #expect(pane.model.design[2]?.name == "sku" && pane.title == "• orders")
        press(#selector(NSResponder.insertTab(_:)))
        // Completed as it is typed, a type loses nothing of its length.
        try type("ch")
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(editor.string == "character varying" && editor.selectedRange() == NSRange(location: 2, length: 15))
        #expect(pane.model.design[2]?.type == "character varying(20)")
        try type("char")
        #expect(pane.model.design[2]?.type == "character(20)")
        press(#selector(NSResponder.insertTab(_:)))
        try type("8")
        #expect(pane.model.design[2]?.type == "character(8)")
        // Decimals are none of its business: on to the default.
        press(#selector(NSResponder.insertTab(_:)))
        try type("'x'")
        #expect(pane.model.design[2]?.defaultValue == "'x'")
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(pane.model.design[2]?.defaultValue == nil && window.firstResponder === table)
        #expect(pane.model.design[2]?.type == "character(8)")
        // Written another way, it is the type it was.
        grid.edit(0, .type)
        try type("int8")
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(pane.model.design[0]?.type == "bigint" && pane.model.design.rows[0].original == pane.model.design[0])
        await waitFor { texts(table, 0)[1] == "bigint" }
    }

    @Test func aTypeIsCompletedAsItIsTyped() async throws {
        let (pane, table, window) = try await grid()
        defer { window.close() }
        let grid = try #require(table.delegate as? TableDesignGrid)
        grid.edit(4, .type)
        let editor = try #require(window.firstResponder as? NSTextView)
        func press(_ command: Selector) { editor.doCommand(by: command) }
        func add(_ text: String) { editor.insertText(text, replacementRange: editor.selectedRange()) }
        editor.selectAll(nil)
        add("t")
        #expect(editor.string == "text")
        add("i")
        #expect(editor.string == "timestamp with time zone" && pane.model.design[4]?.type == "timestamp with time zone")
        press(#selector(NSResponder.moveDown(_:)))
        #expect(editor.string == "timestamp without time zone" && pane.model.design[4]?.type == "timestamp without time zone")
        press(#selector(NSResponder.moveUp(_:)))
        press(#selector(NSResponder.moveUp(_:)))
        #expect(editor.string != "timestamp with time zone" && editor.string.hasPrefix("ti"))
        // Taking away what was completed does not bring it back.
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "ti")
        press(#selector(NSResponder.deleteBackward(_:)))
        #expect(editor.string == "t")
        // What no type starts with is left as it is.
        editor.selectAll(nil)
        add("my_type")
        #expect(editor.string == "my_type" && pane.model.design[4]?.type == "my_type")
        editor.selectAll(nil)
        add("num")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(pane.model.design[4]?.type == "numeric")
        #expect((window.firstResponder as? NSTextView)?.delegate === cell(table, 4, .length)?.textField)
    }

    /// What the drop-down's menu holds once it opens, which no test does: it would be on screen.
    private func opened(_ button: GridPopUpButton?) throws -> NSMenu {
        let button = try #require(button)
        NotificationCenter.default.post(name: NSPopUpButton.willPopUpNotification, object: button)
        return try #require(button.menu)
    }

    private func pick(_ title: String, in menu: NSMenu) throws {
        let place = menu.indexOfItem(withTitle: title)
        try #require(place >= 0)
        menu.performActionForItem(at: place)
    }

    @Test func aTypeIsPickedFromItsMenu() async throws {
        let (pane, table, window) = try await grid()
        defer { window.close() }
        let grid = try #require(table.delegate as? TableDesignGrid)
        let picker = try #require(cell(table, 2, .type)?.typePicker)
        #expect(picker.accessibilityLabel() == "Types" && cell(table, 2, .name)?.typePicker == nil)
        grid.edit(2, .type)
        let types = PostgresDriver().capabilities.columnTypes
        // Its first item is its title, which the menu does not show.
        #expect(try opened(picker).items.dropFirst().map(\.title) == types)
        #expect(try opened(picker).items.dropFirst().map(\.title) == types)
        try pick("uuid", in: opened(picker))
        #expect(pane.model.design[2]?.type == "uuid" && window.firstResponder === table)
        await waitFor { texts(table, 2)[1] == "uuid" }
        #expect(texts(table, 2)[1] == "uuid")

        pane.model.selection = [2]
        pane.model.dropSelection()
        await waitFor { !picker.isEnabled }
        #expect(!picker.isEnabled && (picker.cell as? NSPopUpButtonCell)?.arrowPosition == .noArrow)
    }

    @Test func aListIsPickedFromInItsCells() async throws {
        let (pane, _, window) = try await grid()
        defer { window.close() }
        let model = pane.model
        model.page = .indexes
        model.edit { $0.addIndex(.init(parts: [.init(.column(0))], method: "btree")) }
        var found: NSTableView?
        await waitFor {
            pane.view.layoutSubtreeIfNeeded()
            found = find(pane.view)
            return found?.delegate is DesignListGrid<IndexList> && found?.numberOfRows == 1
        }
        let shown = try #require(found)
        let id = model.design.indexes[0].id
        func button(_ field: IndexField) -> GridPopUpButton? {
            (shown.view(atColumn: IndexField.allCases.firstIndex(of: field)!, row: 0, makeIfNecessary: true) as? DesignListCell<IndexField>)?
                .button
        }
        func checked(_ menu: NSMenu) -> [String] { menu.items.filter { $0.state == .on }.map(\.title) }

        // One of several: the menu opens with the choice that is picked over the cell.
        #expect(button(.method)?.pullsDown == false && button(.method)?.title == "btree")
        var menu = try opened(button(.method))
        #expect(menu.items.map(\.title) == model.capabilities.indexMethods && checked(menu) == ["btree"])
        #expect(button(.method)?.selectedItem?.title == "btree" && model.pickedIndexes == [id])
        try pick("gin", in: menu)
        #expect(model.design[index: id]?.method == "gin")
        await waitFor { button(.method)?.title == "gin" }
        #expect(button(.method)?.title == "gin" && button(.method)?.accessibilityValue() as? String == "gin")
        #expect(checked(try opened(button(.method))) == ["gin"])
        #expect(button(.unique)?.isEnabled == false)

        // As many as wanted: each stays checked.
        #expect(button(.columns)?.pullsDown == true)
        menu = try opened(button(.columns))
        #expect(checked(menu) == ["id"])
        try pick("note", in: menu)
        #expect(model.text(in: .columns, of: model.design.indexes[0]) == "id, note")
        await waitFor { button(.columns)?.title == "id, note" }
        #expect(button(.columns)?.title == "id, note" && button(.columns)?.accessibilityValue() as? String == "id, note")
        #expect(checked(try opened(button(.columns))) == ["id", "note"])

        // Those of a menu inside it work as well.
        model.edit { $0[index: id]?.method = "btree" }
        menu = try opened(button(.columns))
        try pick("note", in: #require(menu.item(withTitle: "Descending")?.submenu))
        #expect(model.text(in: .columns, of: model.design.indexes[0]) == "id, note DESC")
    }

    /// Only an ordered index can be unique. Its drop-down came back as a filled
    /// button, as if the pointer were over it.
    @Test func aDropDownLooksAsBeforeOnceItCanBeUsedAgain() async throws {
        let (pane, _, window) = try await grid()
        defer { window.close() }
        let model = pane.model
        model.page = .indexes
        model.edit { $0.addIndex(.init(parts: [.init(.column(0))], method: "btree")) }
        let id = try #require(model.design.indexes.first?.id)
        func unique() -> GridPopUpButton? {
            guard let shown = find(pane.view), shown.delegate is DesignListGrid<IndexList>, shown.numberOfRows == 1 else { return nil }
            let place = IndexField.allCases.firstIndex(of: .unique)!
            return (shown.view(atColumn: place, row: 0, makeIfNecessary: true) as? DesignListCell<IndexField>)?.button
        }
        await waitFor {
            pane.view.layoutSubtreeIfNeeded()
            return unique()?.isEnabled == true
        }
        func picture() async throws -> Data {
            try await Task.sleep(for: .milliseconds(300))
            let image = try #require(pane.view.bitmapImageRepForCachingDisplay(in: pane.view.bounds))
            pane.view.cacheDisplay(in: pane.view.bounds, to: image)
            return try #require(image.tiffRepresentation)
        }
        let before = try await picture()
        model.edit { $0[index: id]?.method = "gin" }
        await waitFor { unique()?.isEnabled == false }
        #expect(try await picture() != before)
        model.edit { $0[index: id]?.method = "btree" }
        await waitFor { unique()?.isEnabled == true }
        let looksTheSame = try await picture() == before
        #expect(looksTheSame)
    }

    @Test func theToolbarActsOnTheRowsPicked() async throws {
        let (pane, table, window) = try await grid()
        defer { window.close() }
        let model = pane.model
        table.selectRowIndexes([1, 2], byExtendingSelection: false)
        #expect(model.selection == [1, 2] && model.selected == nil)
        model.keySelection()
        #expect(model.design.key == [0, 1, 2])
        model.keySelection()
        #expect(model.design.key == [0])
        model.dropSelection()
        #expect(model.design.rows.filter(\.isDropped).map(\.id) == [1, 2] && model.keepsSelection && !model.canKeySelection)
        await waitFor { cell(table, 1, .name)?.textField?.isEditable == false }
        model.dropSelection()
        #expect(!model.isEdited)

        #expect(model.preview.note == "Nothing has been changed.")
        model.addColumn()
        #expect(model.preview.note == "A column has no name.")
        // The keyboard goes to the new row's name.
        await waitFor { table.numberOfRows == 6 && ((window.firstResponder as? NSTextView)?.delegate as? NSView)?.superview === cell(table, 5, .name) }
        model.type("x", in: .name, of: 5, from: model.design.rows[5].column)
        model.type("numeric(4,1)", in: .type, of: 5, from: model.design.rows[5].column)
        #expect(model.preview.sql == "BEGIN;\none;\ntwo;\nCOMMIT;\n" && model.preview.note == nil)
        // A new row dropped is gone, and no longer picked.
        model.dropSelection()
        #expect(model.design.rows.count == 5 && model.selection.isEmpty)
    }

    // MARK: Under the grid

    @Test func theBoxOffersWhatTheTypeCanHave() async throws {
        let (pane, _, window) = try await grid()
        defer { window.close() }
        let model = pane.model
        #expect(model.sources(0) == [.plain, .identityAlways, .identityByDefault, .stored])
        #expect(model.sources(4) == [.plain, .stored])
        let rows = model.design.rows
        #expect(model.hasCollation(rows[2].column) && model.hasCollation(rows[4].column) && !model.hasCollation(rows[0].column))
        #expect(!model.canUpdateToNow(rows[3].column))

        let collation = model.collation(4)
        collation.wrappedValue = ""
        #expect(!model.isEdited)
        collation.wrappedValue = "de_DE"
        #expect(model.design[4]?.collation == "pg_catalog.\"de_DE\"" && collation.wrappedValue == "de_DE")
        collation.wrappedValue = "mine"
        #expect(model.design[4]?.collation == "mine" && collation.wrappedValue == "mine")
        // A type without one loses it, and has it back when typed back.
        let start = try #require(model.design[4])
        model.type("integer", in: .type, of: 4, from: start)
        #expect(model.design[4]?.collation == nil)
        model.type("text", in: .type, of: 4, from: start)
        #expect(model.design[4]?.collation == "mine")
    }

    /// MySQL refuses the current time to other decimals than the column has.
    @Test func updatingToNowFollowsThePrecision() throws {
        kept.append(store(ServerDriver(capabilities: MySQLDriver().capabilities)))
        let model = TableDesignModel(place: TablePlace(connection: "s"), store: kept.last)
        model.edit { $0.addColumn(.init(name: "at", type: "datetime(6)")) }
        #expect(model.canUpdateToNow(model.design.rows[0].column) && model.sources(0) == [.plain, .stored, .virtual])
        model.updatesToNow(0).wrappedValue = true
        #expect(model.design[0]?.onUpdate == "CURRENT_TIMESTAMP(6)")
        model.type("", in: .length, of: 0, from: try #require(model.design[0]))
        #expect(model.design[0]?.onUpdate == "CURRENT_TIMESTAMP")
        model.type("int", in: .type, of: 0, from: try #require(model.design[0]))
        #expect(model.design[0]?.onUpdate == nil && model.sources(0).contains(.autoIncrement))
    }

    /// MySQL's `decimal` alone keeps no decimals; Postgres's `numeric` keeps all.
    @Test func aTypeThatNeedsALengthIsNotSavedWithout() throws {
        func model(_ driver: any DatabaseDriver, _ type: String) throws -> TableDesignModel {
            kept.append(store(ServerDriver(capabilities: driver.capabilities)))
            let model = TableDesignModel(place: TablePlace(connection: "s"), store: kept.last)
            model.edit {
                $0.table.name = "t"
                $0.addColumn(.init(name: "price", type: type))
            }
            return model
        }
        for type in ["decimal", "numeric", "decimal unsigned", "varchar"] {
            let model = try model(MySQLDriver(), type)
            #expect(model.preview.sql.isEmpty && model.preview.note?.hasPrefix("The column price needs a length") == true, "\(type)")
            model.review()
            #expect(model.problem?.hasPrefix("The column price needs a length") == true, "\(type)")
            model.type("12", in: .length, of: 0, from: try #require(model.design[0]))
            #expect(model.preview.note == nil && !model.preview.sql.isEmpty, "\(type)")
        }
        for type in ["numeric", "character varying"] {
            #expect(try model(PostgresDriver(), type).preview.note == nil, "\(type)")
        }
    }

    @Test func theCollationListNarrowsAsItIsTyped() throws {
        var name = "C"
        let picker = CollationPicker(name: Binding(get: { name }, set: { name = $0 }), names: ["C", "de_DE", "en_US"])
        let list = CollationPicker.Coordinator(picker)
        let box = NSComboBox()
        box.usesDataSource = true
        box.dataSource = list
        box.stringValue = "de"
        list.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: box))
        #expect(list.shown == ["de_DE"] && name == "de")
        // Opened after typing, it lists what is typed.
        list.comboBoxWillPopUp(Notification(name: NSComboBox.willPopUpNotification, object: box))
        #expect(list.shown == ["de_DE"])
        box.delegate = list
        box.selectItem(at: 0)
        #expect(name == "de_DE")
        // Opened again after a pick, it lists them all.
        list.comboBoxWillPopUp(Notification(name: NSComboBox.willPopUpNotification, object: box))
        #expect(list.shown.count == 3)
    }

    // MARK: Foreign keys

    @Test func aForeignKeyIsPickedFromTheCatalog() async throws {
        let driver = ServerDriver(capabilities: PostgresDriver().capabilities)
        @Sendable nonisolated func table(_ name: String, _ columns: [String]) -> CatalogNode {
            CatalogNode(name: name, kind: "table", children: columns.map { CatalogNode(name: $0, kind: "column") })
        }
        driver.state.withLock {
            $0.catalog = [
                CatalogNode(name: "crm", kind: "schema", children: [table("people", ["id", "name"])]),
                CatalogNode(
                    name: "shop", kind: "schema",
                    children: [
                        table("customers", ["code", "id"]), table("orders", ["id", "note"]), CatalogNode(name: "v", kind: "view"),
                    ]),
            ]
            $0.others["customers"] = TableDescription(columns: [], primaryKey: .init(name: "k", columns: ["id"]))
        }
        kept.append(store(driver))
        let pane = TableDesignPane(
            place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), connections: kept.last,
            appearance: Appearance())
        let model = pane.model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        defer { window.close() }
        pane.viewDidAttach()
        await waitFor { model.phase == .ready }
        model.page = .foreignKeys
        await waitFor { !model.referencedTables.isEmpty }
        #expect(model.referencedTables.map(\.name) == ["people", "customers"])
        model.addForeignKey()
        let id = try #require(model.pickedForeignKeys.first)

        var found: NSTableView?
        await waitFor {
            pane.view.layoutSubtreeIfNeeded()
            found = find(pane.view)
            return found?.delegate is DesignListGrid<ForeignKeyList> && found?.numberOfRows == 1
        }
        let shown = try #require(found)
        let list = ForeignKeyList(model: model)
        func cell(_ field: ForeignKeyField) -> DesignListCell<ForeignKeyField>? {
            shown.view(atColumn: ForeignKeyField.allCases.firstIndex(of: field)!, row: 0, makeIfNecessary: true) as? DesignListCell<ForeignKeyField>
        }
        // The keyboard goes to the new key's name.
        await waitFor { ((window.firstResponder as? NSTextView)?.delegate as? NSView)?.superview === cell(.name) }
        (window.firstResponder as? NSTextView)?.insertText("to_customer", replacementRange: NSRange(location: 0, length: 0))
        #expect(model.design[foreignKey: id]?.name == "to_customer")

        func pick(_ title: String, _ field: ForeignKeyField, in group: String? = nil) throws {
            var menu = list.menu(for: field, of: id)
            if let group { menu = try #require(menu.item(withTitle: group)?.submenu) }
            try #require(menu.item(withTitle: title) as? DesignMenuItem).pick()
        }
        #expect(list.menu(for: .referencedColumns, of: id).items.map(\.isEnabled) == [false])
        try pick("note", .columns)
        #expect(list.menu(for: .table, of: id).items.map(\.title) == ["orders", "crm", "customers"])
        try pick("customers", .table)
        // It points at the primary key unless told otherwise.
        await waitFor { model.design[foreignKey: id]?.reference == .table(schema: "shop", name: "customers", columns: ["id"]) }
        try pick("code", .referencedColumns)
        #expect(model.preview.note == "The foreign key to_customer has 1 column but points at 2.")
        try pick("code", .referencedColumns)
        try pick("SET NULL", .onDelete)
        #expect(model.preview.note == nil && model.design[foreignKey: id]?.onDelete == "SET NULL")
        await waitFor { cell(.table)?.button?.title == "customers" && cell(.onDelete)?.button?.title == "SET NULL" }
        #expect(cell(.columns)?.button?.title == "note" && cell(.referencedColumns)?.button?.title == "id")

        try pick("people", .table, in: "crm")
        #expect(model.text(in: .table, of: model.design.foreignKeys[0]) == "crm.people")
        try pick("orders", .table)
        #expect(model.design[foreignKey: id]?.reference == .itself([]))
        model.dropForeignKeys()
        #expect(!model.isEdited && model.pickedForeignKeys.isEmpty)
    }

    /// MySQL reads a key with its database, and its catalog has none:
    /// picking the table a key already points at is no edit.
    @Test func pickingTheSameTableChangesNothing() async throws {
        let driver = ServerDriver(hasSchemas: false, capabilities: MySQLDriver().capabilities)
        driver.state.withLock {
            $0.catalog = [CatalogNode(name: "people", kind: "table"), CatalogNode(name: "orders", kind: "table")]
            $0.table?.foreignKeys = [
                .init(name: "k", columns: ["id"], referencedSchema: "app", referencedTable: "people", referencedColumns: ["id"])
            ]
        }
        kept.append(store(driver))
        let model = TableDesignModel(place: TablePlace(connection: "s", database: "app", table: "orders"), store: kept.last)
        model.loadIfNeeded()
        await waitFor { model.phase == .ready }
        model.page = .foreignKeys
        await waitFor { model.referencedTables.map(\.name) == ["people"] }
        #expect(model.text(in: .table, of: model.design.foreignKeys[0]) == "people")
        let people = try #require(model.choices(in: .table, of: 0).first { $0.title == "people" })
        #expect(people.isPicked && people.group == nil)
        people.pick()
        #expect(!model.isEdited)
    }

    // MARK: Unique and check constraints

    @Test func constraintsAreEditedInTheirGrid() async throws {
        let driver = ServerDriver(capabilities: PostgresDriver().capabilities)
        driver.state.withLock {
            $0.table?.uniqueConstraints = [.init(name: "one_note", columns: ["note"])]
            $0.table?.checks = [.init(name: "positive", expression: "(id > 0)")]
        }
        kept.append(store(driver))
        let pane = TableDesignPane(
            place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), connections: kept.last,
            appearance: Appearance())
        let model = pane.model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        defer { window.close() }
        pane.viewDidAttach()
        await waitFor { model.phase == .ready }
        model.page = .constraints
        var found: NSTableView?
        await waitFor {
            pane.view.layoutSubtreeIfNeeded()
            found = find(pane.view)
            return found?.delegate is DesignListGrid<ConstraintList> && found?.numberOfRows == 2
        }
        let shown = try #require(found)
        let grid = try #require(shown.delegate as? DesignListGrid<ConstraintList>)
        let list = ConstraintList(model: model)
        func cell(_ field: ConstraintField, _ row: Int) -> DesignListCell<ConstraintField>? {
            shown.view(atColumn: ConstraintField.allCases.firstIndex(of: field)!, row: row, makeIfNecessary: true)
                as? DesignListCell<ConstraintField>
        }
        func hasKeyboard(_ field: ConstraintField, _ row: Int) -> Bool {
            ((window.firstResponder as? NSTextView)?.delegate as? NSView)?.superview === cell(field, row)
        }
        func press(_ command: Selector) { window.firstResponder?.doCommand(by: command) }
        func pick(_ title: String, _ field: ConstraintField, of id: Int) throws {
            try #require(list.menu(for: field, of: id).item(withTitle: title) as? DesignMenuItem).pick()
        }

        // Each kind has only what is its own, and one that is there stays of its kind.
        #expect(cell(.columns, 0)?.button?.title == "note" && cell(.columns, 0)?.button?.isEnabled == true)
        #expect(cell(.expression, 0)?.textField?.isEditable == false && cell(.kind, 0)?.button?.isEnabled == false)
        #expect(cell(.expression, 1)?.textField?.stringValue == "(id > 0)" && cell(.columns, 1)?.button?.isEnabled == false)

        // Tab goes over what cannot be typed in; Escape takes back what was typed.
        grid.edit(0)
        #expect(hasKeyboard(.name, 0))
        press(#selector(NSResponder.insertTab(_:)))
        #expect(hasKeyboard(.name, 1))
        press(#selector(NSResponder.insertTab(_:)))
        #expect(hasKeyboard(.expression, 1) && model.pickedConstraints == [1])
        (window.firstResponder as? NSTextView)?.insertText("(id > 5)", replacementRange: NSRange(location: 0, length: 8))
        #expect(model.design[constraint: 1]?.expression == "(id > 5)")
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(!model.isEdited)

        // A new one starts at its name, and can still be made the other kind.
        model.addConstraint()
        let id = try #require(model.pickedConstraints.first)
        await waitFor { shown.numberOfRows == 3 && hasKeyboard(.name, 2) }
        #expect(hasKeyboard(.name, 2))
        #expect(model.preview.note == "The new unique constraint needs a column.")
        try pick("id", .columns, of: id)
        try pick("note", .columns, of: id)
        #expect(model.text(in: .columns, of: model.design.constraints[2]) == "id, note" && model.preview.note == nil)
        try pick("Check", .kind, of: id)
        #expect(model.preview.note == "The new check needs an expression.")
        await waitFor { cell(.expression, 2)?.textField?.isEditable == true && cell(.columns, 2)?.button?.title == "" }
        #expect(cell(.expression, 2)?.textField?.isEditable == true)

        model.dropConstraints()
        #expect(!model.isEdited && model.pickedConstraints.isEmpty)
        model.pickedConstraints = [0, 1]
        model.dropConstraints()
        #expect(model.keepsConstraints && model.isEdited)
        model.dropConstraints()
        #expect(!model.isEdited)
    }

    // MARK: Indexes

    @Test func indexesAreEditedInTheirGrid() async throws {
        let driver = ServerDriver(capabilities: PostgresDriver().capabilities)
        driver.state.withLock {
            $0.table?.indexes = [
                .init(
                    name: "some", parts: [.init(.expression("lower(note)")), .init(.column("id"), isDescending: true)],
                    includedColumns: ["note"], method: "btree", predicate: "(id > 0)"),
                .init(name: "apart", parts: [.init(.column("id"))], method: "gist", constraint: "apart"),
            ]
        }
        kept.append(store(driver))
        let pane = TableDesignPane(
            place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), connections: kept.last,
            appearance: Appearance())
        let model = pane.model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        defer { window.close() }
        pane.viewDidAttach()
        await waitFor { model.phase == .ready }
        model.page = .indexes
        var found: NSTableView?
        await waitFor {
            pane.view.layoutSubtreeIfNeeded()
            found = find(pane.view)
            return found?.delegate is DesignListGrid<IndexList> && found?.numberOfRows == 2
        }
        let shown = try #require(found)
        let list = IndexList(model: model)
        func cell(_ field: IndexField, _ row: Int) -> DesignListCell<IndexField>? {
            shown.view(atColumn: IndexField.allCases.firstIndex(of: field)!, row: row, makeIfNecessary: true)
                as? DesignListCell<IndexField>
        }
        func pick(_ title: String, _ field: IndexField, of id: Int, in group: String? = nil) throws {
            var menu = list.menu(for: field, of: id)
            if let group { menu = try #require(menu.item(withTitle: group)?.submenu) }
            try #require(menu.item(withTitle: title) as? DesignMenuItem).pick()
        }
        func columns(_ place: Int) -> String { model.text(in: .columns, of: model.design.indexes[place]) }

        #expect(cell(.columns, 0)?.button?.title == "(lower(note)), id DESC INCLUDE (note) WHERE (id > 0)")
        // One of a constraint can only be dropped.
        #expect(cell(.name, 1)?.textField?.isEditable == false && cell(.columns, 1)?.button?.isEnabled == false)

        // Taken out and put back, a part is as it was, but last.
        try pick("id", .columns, of: 0)
        try pick("id", .columns, of: 0)
        #expect(!model.isEdited)
        try pick("(lower(note))", .columns, of: 0)
        try pick("(lower(note))", .columns, of: 0)
        #expect(columns(0) == "id DESC, (lower(note)) INCLUDE (note) WHERE (id > 0)")
        model.pickedIndexes = [0]
        model.dropIndexes()
        #expect(model.keepsIndexes)
        model.dropIndexes()

        model.addIndex()
        let id = try #require(model.pickedIndexes.first)
        await waitFor {
            shown.numberOfRows == 3
                && ((window.firstResponder as? NSTextView)?.delegate as? NSView)?.superview === cell(.name, 2)
        }
        #expect(shown.numberOfRows == 3 && model.design[index: id]?.method == "btree")
        try pick("note", .columns, of: id)
        try pick("id", .columns, of: id)
        try pick("note", .columns, of: id, in: "Descending")
        try pick("Yes", .unique, of: id)
        #expect(columns(2) == "note DESC, id" && model.design[index: id]?.isUnique == true)
        // Only an ordered index is unique, or has an order.
        try pick("gin", .method, of: id)
        #expect(columns(2) == "note, id" && model.design[index: id]?.isUnique == false && !list.has(.unique, id))
        #expect(list.menu(for: .columns, of: id).item(withTitle: "Descending") == nil)
        #expect(list.menu(for: .method, of: id).items.map(\.title) == driver.capabilities.indexMethods)
        model.dropIndexes()
        #expect(model.design.indexes.count == 2)
    }

    @Test func aUniqueIndexSaysWhereItGoes() async throws {
        func model(_ capabilities: DriverCapabilities) async throws -> TableDesignModel {
            let driver = ServerDriver(capabilities: capabilities)
            driver.state.withLock {
                $0.table?.indexes = [
                    .init(name: "start", parts: [.init(.column("note"), prefixLength: 9)], isUnique: true, method: "btree")
                ]
            }
            kept.append(store(driver))
            let model = TableDesignModel(
                place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), store: kept.last)
            model.load()
            await waitFor { model.phase == .ready }
            // Of part of a column, it stays an index.
            #expect(model.phase == .ready && model.indexNote == nil)
            return model
        }
        let mysql = try await model(MySQLDriver().capabilities)
        mysql.addIndex()
        let id = try #require(mysql.pickedIndexes.first)
        mysql.edit { $0[index: id]?.isUnique = true }
        #expect(mysql.indexNote == nil)
        mysql.edit { $0[index: id]?.parts = [.init(.column(0))] }
        #expect(mysql.indexNote?.contains("listed under Constraints") == true)
        mysql.edit { $0[index: id]?.isUnique = false }
        #expect(mysql.indexNote == nil)

        let postgres = try await model(PostgresDriver().capabilities)
        postgres.edit { $0.addIndex(.init(parts: [.init(.column(0))], isUnique: true)) }
        #expect(postgres.indexNote == nil)
    }

    // MARK: The split

    private func splitView(in view: NSView) -> NSSplitView? {
        view as? NSSplitView ?? view.subviews.lazy.compactMap { self.splitView(in: $0) }.first
    }

    @Test func theDividerStaysWhereItIsPut() async throws {
        let (pane, _, window) = try await grid()
        defer { window.close() }
        window.setContentSize(NSSize(width: 900, height: 700))
        func share() async throws -> CGFloat {
            try? await Task.sleep(for: .milliseconds(150))
            pane.view.layoutSubtreeIfNeeded()
            let split = try #require(splitView(in: pane.view))
            return split.arrangedSubviews[0].frame.height / split.bounds.height
        }
        #expect(abs(try await share() - 0.72) < 0.02)
        let split = try #require(splitView(in: pane.view))
        split.setPosition(split.bounds.height * 0.35, ofDividerAt: 0)
        #expect(abs(try await share() - 0.35) < 0.02)
        // The first edit puts SQL where the note was, and taking it back the note.
        pane.model.edit { $0[2]?.name = "sku" }
        #expect(abs(try await share() - 0.35) < 0.02)
        pane.model.selection = [2]
        #expect(abs(try await share() - 0.35) < 0.02)
        pane.model.edit { $0[2]?.name = "code" }
        #expect(!pane.model.isEdited)
        #expect(abs(try await share() - 0.35) < 0.02)
        // Nor does another size of window or reading the table again move it.
        window.setContentSize(NSSize(width: 900, height: 500))
        #expect(abs(try await share() - 0.35) < 0.02)
        pane.model.load()
        await waitFor { pane.model.phase == .ready }
        #expect(abs(try await share() - 0.35) < 0.02)
    }

    /// A design tab on `orders`, read, of a driver that works as PostgreSQL does.
    private func designing(
        scripts: (any DatabaseDriver)? = nil, _ change: @Sendable (inout ServerDriver.State) -> Void = { _ in }
    ) async -> TableDesignModel {
        var driver = ServerDriver(dialect: .postgres, capabilities: PostgresDriver().capabilities)
        driver.scripts = scripts
        driver.state.withLock { change(&$0) }
        kept.append(store(driver))
        let model = TableDesignModel(
            place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), store: kept.last)
        model.loadIfNeeded()
        await waitFor { model.phase == .ready }
        return model
    }

    @Test func aTriggersNameAndItsStatementAgree() async throws {
        let model = await designing {
            $0.table?.triggers = [
                .init(
                    name: "touch", definition: "CREATE TRIGGER touch BEFORE INSERT ON shop.orders FOR EACH ROW EXECUTE FUNCTION shop.touch()",
                    functionDefinition: "CREATE OR REPLACE FUNCTION shop.touch() ...", comment: "said")
            ]
        }
        model.page = .triggers
        let list = TriggerList(model: model)
        #expect(list.fields == [.name, .enabled, .comment])
        #expect(TriggerField.allCases.map { list.text(in: $0, of: 0) } == ["touch", "Yes", "said"])
        #expect(!model.isEdited && model.pickedTrigger == nil)

        // Typed in the grid, the name is written into the statement as a name is.
        list.type("Touch It", in: .name, of: 0)
        #expect(model.design[trigger: 0]?.definition.hasPrefix("CREATE TRIGGER \"Touch It\" BEFORE INSERT") == true)
        // Typed in the statement, it is read as the database will have it.
        let definition = model.definition(ofTrigger: 0)
        definition.wrappedValue = "CREATE TRIGGER Later BEFORE INSERT ON shop.orders FOR EACH ROW EXECUTE FUNCTION shop.touch()"
        #expect(list.text(in: .name, of: 0) == "later")
        definition.wrappedValue = "CREATE TRIGGER "
        #expect(model.design.problem == "A trigger's statement does not say its name.")
        definition.wrappedValue = "CREATE TRIGGER touch BEFORE INSERT ON shop.orders FOR EACH ROW EXECUTE FUNCTION shop.touch()"
        #expect(!model.isEdited)

        try #require(list.menu(for: .enabled, of: 0).item(withTitle: "No") as? DesignMenuItem).pick()
        #expect(model.design[trigger: 0]?.isEnabled == false)
        model.function(ofTrigger: 0).wrappedValue = "CREATE OR REPLACE FUNCTION shop.touch() -- edited"
        #expect(try model.design.draft().triggers[0].value.functionDefinition == "CREATE OR REPLACE FUNCTION shop.touch() -- edited")
    }

    @Test func aFailedSaveMarksTheTriggerItPointsInto() async throws {
        let model = await designing(scripts: PostgresDriver())
        model.addTrigger()
        model.addTrigger()
        let function = model.function(ofTrigger: 0)
        function.wrappedValue = "\n" + function.wrappedValue.replacingOccurrences(of: "RETURN NEW", with: "RETRUN NEW")
        model.page = .columns
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        let review = try #require(shown)
        let before = try #require(review.script.sql.range(of: "RETRUN")).lowerBound
        let position = review.script.sql.unicodeScalars.distance(from: review.script.sql.startIndex, to: before) + 1
        review.onFailed(DatabaseError(kind: .query, message: "bad", position: position))
        #expect(model.page == .triggers && model.pickedTriggers == [0])
        let mark = try #require(model.mark)
        #expect(mark.text == function.wrappedValue && (mark.text as NSString).substring(with: mark.range) == "RETRUN")
    }

    @Test func aNewTriggerStartsFromOneThatRuns() async throws {
        let model = await designing()
        model.page = .triggers
        model.addTrigger()
        model.addTrigger()
        #expect(model.design.triggers.map(\.value.name) == ["new_trigger", "new_trigger_2"])
        #expect(model.pickedTrigger?.id == 1 && model.triggerToEdit == 1 && model.design.problem == nil)
        let new = try #require(model.design[trigger: 0])
        #expect(new.definition == "CREATE TRIGGER new_trigger BEFORE INSERT ON shop.orders\nFOR EACH ROW EXECUTE FUNCTION shop.new_trigger()")
        #expect(new.function.hasPrefix("CREATE OR REPLACE FUNCTION shop.new_trigger() RETURNS trigger"))

        model.dropTriggers()
        #expect(model.design.triggers.count == 1 && model.pickedTriggers.isEmpty && !model.canEditTriggers)
    }

    @Test func aTriggerIsCompletedFromTheDatabaseAndTheTableAsDesigned() async throws {
        let model = await designing()
        var asked: [String] = []
        model.names.onNeeded = { asked.append("\($0) \($1 ?? "-")") }
        model.addTrigger()
        #expect(asked.isEmpty)
        // Either editor has the names read, and only the first edit does.
        model.function(ofTrigger: 0).wrappedValue += " "
        model.definition(ofTrigger: 0).wrappedValue += " "
        #expect(asked == ["s app"])

        let columns = model.design.rows.map(\.column.name)
        #expect(!columns.isEmpty && model.triggerNames.triggerColumns.map(\.name) == columns)
        #expect(model.triggerNames.routineSyntax != nil)
        let gone = model.design.rows[0].id
        model.edit {
            $0.drop(gone)
            $0.addColumn(.init(name: "added", type: "uuid"))
        }
        #expect(model.triggerNames.triggerColumns.map(\.name) == columns.dropFirst() + ["added"])
        #expect(model.triggerNames.triggerColumns.last?.detail == "uuid")
    }

    @Test func bothEditorsOfATriggerFollowTheSettingsAndHaveItsNames() async throws {
        let driver = ServerDriver(dialect: .postgres, capabilities: PostgresDriver().capabilities)
        kept.append(store(driver))
        var appearance = Appearance()
        appearance.databaseHintsParameters = false
        let pane = TableDesignPane(
            place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), connections: kept.last,
            appearance: appearance)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane.view
        pane.viewDidAttach()
        await waitFor { pane.model.phase == .ready }
        pane.model.page = .triggers
        pane.model.addTrigger()
        func editors(in view: NSView) -> [CodeTextView] {
            view.subviews.flatMap { ($0 as? CodeTextView).map { [$0] } ?? editors(in: $0) }
        }
        func shown() -> [CodeTextView] {
            pane.view.layoutSubtreeIfNeeded()
            return editors(in: pane.view).filter(\.isEditable)
        }
        await waitFor { shown().count == 2 }
        for editor in shown() {
            #expect(editor.assistance == EditorAssistance(appearance))
            #expect(editor.names?.triggerColumns.map(\.name) == ["id", "note"])
        }
        pane.apply(Appearance())
        await waitFor { shown().allSatisfy { $0.assistance == EditorAssistance(Appearance()) } }
    }

    @Test func anOptionBringsWhatGoesWithIt() async throws {
        let model = await designing {
            $0.table?.comment = "orders"
            $0.table?.options = [
                .init(id: "engine", label: "Engine", value: "InnoDB"), .init(id: "charset", label: "Character Set", value: "utf8mb4"),
                .init(id: "collation", label: "Collation", value: "utf8mb4_bin"),
            ]
        }
        // What the server lists, then what the table has besides.
        let options = model.tableOptions
        #expect(options.map(\.id) == ["charset", "collation", "engine"])
        #expect(options[0].names == ["latin1"] && options[2].names.isEmpty)
        #expect(model.comment.wrappedValue == "orders" && model.option(options[2]).wrappedValue == "InnoDB")

        model.option(options[0]).wrappedValue = "latin1"
        #expect(model.design.options.map(\.value) == ["InnoDB", "latin1", "latin1_swedish_ci"])
        model.option(options[1]).wrappedValue = "utf8mb4_bin"
        model.comment.wrappedValue = "other"
        #expect(model.isEdited)
        model.comment.wrappedValue = "orders"
        #expect(model.design.options.map(\.value) == ["InnoDB", "utf8mb4", "utf8mb4_bin"] && !model.isEdited)
    }

    /// The bar over each text says whether saving writes it.
    @Test func aTriggerAndItsFunctionSayWhatIsNotSaved() async {
        let model = await designing {
            $0.table?.triggers = [.init(name: "touch", definition: "CREATE TRIGGER touch", functionDefinition: "CREATE FUNCTION f()")]
        }
        func unsaved(_ id: Int) -> [Bool] { [model.hasUnsavedDefinition(ofTrigger: id), model.hasUnsavedFunction(ofTrigger: id)] }
        #expect(unsaved(0) == [false, false])
        model.function(ofTrigger: 0).wrappedValue = "CREATE FUNCTION f() --"
        #expect(unsaved(0) == [false, true])
        model.function(ofTrigger: 0).wrappedValue = "CREATE FUNCTION f()"
        model.definition(ofTrigger: 0).wrappedValue = "CREATE TRIGGER other"
        #expect(unsaved(0) == [true, false])
        model.addTrigger()
        #expect(model.pickedTrigger.map { unsaved($0.id)[0] } == true)
    }

    /// A name is another one's at every key while it is typed: what was
    /// written of the function is not lost to that.
    @Test func aFunctionTheTriggerNoLongerRunsIsNotSaved() async {
        let start = "CREATE TRIGGER touch BEFORE INSERT ON shop.orders FOR EACH ROW EXECUTE FUNCTION "
        let old = "CREATE OR REPLACE FUNCTION shop.f() RETURNS trigger"
        let model = await designing {
            $0.table?.triggers = [.init(name: "touch", definition: start + "shop.f()", functionDefinition: old)]
        }
        let (trigger, function) = (model.definition(ofTrigger: 0), model.function(ofTrigger: 0))
        function.wrappedValue = old + " -- mine"
        trigger.wrappedValue = start + "shop.g()"
        #expect(model.isFunctionLocked(ofTrigger: 0) && function.wrappedValue == old && !model.hasUnsavedFunction(ofTrigger: 0))
        #expect(model.design[trigger: 0]?.function == old)
        function.wrappedValue = "typed while locked"
        trigger.wrappedValue = start
        #expect(model.isFunctionLocked(ofTrigger: 0) && function.wrappedValue == old)
        trigger.wrappedValue = start + "shop.f()"
        #expect(!model.isFunctionLocked(ofTrigger: 0) && function.wrappedValue == old + " -- mine")
        #expect(model.design[trigger: 0]?.function == old + " -- mine")
        // Made into another, then run: both are the user's.
        function.wrappedValue = "CREATE FUNCTION shop.go() RETURNS trigger"
        for name in ["shop.g()", "shop.go()"] { trigger.wrappedValue = start + name }
        #expect(!model.isFunctionLocked(ofTrigger: 0) && function.wrappedValue.contains("shop.go()") && model.hasUnsavedFunction(ofTrigger: 0))
        trigger.wrappedValue = start + "shop.other()"
        model.load()
        await waitFor { model.phase == .ready && !model.isEdited }
        #expect(!model.isFunctionLocked(ofTrigger: 0))
    }

    /// The same in the editors themselves, whichever way the name comes back.
    @Test func undoingInTheTriggerBringsBackTheFunction() async throws {
        let model = await designing {
            $0.table?.triggers = [
                .init(
                    name: "touch", definition: "CREATE TRIGGER touch BEFORE INSERT ON shop.orders FOR EACH ROW EXECUTE FUNCTION shop.f()",
                    functionDefinition: "CREATE OR REPLACE FUNCTION shop.f() RETURNS trigger")
            ]
        }
        model.page = .triggers
        model.pickedTriggers = [0]
        let view = NSHostingView(rootView: TableDesignView(model: model))
        view.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 950, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.orderFrontRegardless()
        func editor(_ label: String, in view: NSView) -> CodeTextView? {
            if let editor = view as? CodeTextView, editor.accessibilityLabel() == label { return editor }
            return view.subviews.lazy.compactMap { editor(label, in: $0) }.first
        }
        await waitFor {
            view.layoutSubtreeIfNeeded()
            return editor("Function", in: view)?.string.isEmpty == false && editor("Trigger", in: view)?.string.isEmpty == false
        }
        let (trigger, function) = (try #require(editor("Trigger", in: view)), try #require(editor("Function", in: view)))
        func type(_ text: String, in editor: CodeTextView, fromEnd: Int = 0) {
            window.makeFirstResponder(editor)
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length - fromEnd, length: 0))
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        type(" -- mine", in: function)
        let mine = function.string
        #expect(mine.hasSuffix("-- mine") && model.design[trigger: 0]?.function == mine)
        for goBack in [{ trigger.deleteBackward(nil) }, { trigger.undo(nil) }] {
            type("x", in: trigger, fromEnd: 2)
            await waitFor { view.layoutSubtreeIfNeeded(); return !function.isEditable }
            #expect(!function.isEditable && function.string != mine)
            goBack()
            await waitFor { view.layoutSubtreeIfNeeded(); return function.isEditable && function.string == mine }
            #expect(function.isEditable && function.string == mine && model.design[trigger: 0]?.function == mine)
        }
    }

    /// The template of a function is made only for the trigger to run it.
    @Test func anUnusedTemplateIsNotSaved() async throws {
        let model = await designing()
        model.addTrigger()
        let id = try #require(model.pickedTriggers.first)
        let (trigger, function) = (model.definition(ofTrigger: id), model.function(ofTrigger: id))
        let (statement, template) = (trigger.wrappedValue, function.wrappedValue)
        #expect(model.hasUnsavedFunction(ofTrigger: id))
        trigger.wrappedValue = statement.replacingOccurrences(of: "shop.new_trigger()", with: "shop.audit()")
        #expect(function.wrappedValue == template && !model.hasUnsavedFunction(ofTrigger: id) && !model.isFunctionLocked(ofTrigger: id))
        #expect(model.runsItsFunction(trigger: id) == false && model.design[trigger: id]?.function == "")
        // Written over, it is to be saved, whatever the trigger says.
        function.wrappedValue = template + " -- mine"
        #expect(model.hasUnsavedFunction(ofTrigger: id) && model.design[trigger: id]?.function == template + " -- mine")
        function.wrappedValue = template
        #expect(!model.hasUnsavedFunction(ofTrigger: id))
        trigger.wrappedValue = statement
        #expect(model.hasUnsavedFunction(ofTrigger: id) && model.design[trigger: id]?.function == template)
    }

    @Test func aFunctionIsSaidToRunOnlyWhereItDoes() async {
        let start = "CREATE TRIGGER touch BEFORE INSERT ON shop.orders FOR EACH ROW EXECUTE FUNCTION "
        let model = await designing {
            $0.table?.triggers = [
                .init(
                    name: "touch", definition: start + "f()", function: CatalogObject(kind: .function, schema: "shop", name: "f"),
                    functionDefinition: "CREATE OR REPLACE FUNCTION shop.f() RETURNS trigger"),
                .init(
                    name: "skip", definition: start + "suppress_redundant_updates_trigger()",
                    function: CatalogObject(kind: .function, schema: "pg_catalog", name: "suppress_redundant_updates_trigger")),
            ]
        }
        #expect(model.runsItsFunction(trigger: 0) == true && model.fixedFunction(ofTrigger: 0) == nil)
        for (function, runs) in [("shop.g()", false), ("other.f()", false), ("", false), ("shop.F()", true)] {
            model.definition(ofTrigger: 0).wrappedValue = start + function
            #expect(model.runsItsFunction(trigger: 0) == runs, "\(function)")
        }
        // One whose text was taken out can be written again.
        model.function(ofTrigger: 0).wrappedValue = ""
        #expect(model.runsItsFunction(trigger: 0) == nil && model.fixedFunction(ofTrigger: 0) == nil)
        // There is no SQL of a built-in one.
        #expect(model.fixedFunction(ofTrigger: 1) == "suppress_redundant_updates_trigger()")
        model.addTrigger()
        #expect(model.pickedTrigger.map { model.runsItsFunction(trigger: $0.id) == true && model.fixedFunction(ofTrigger: $0.id) == nil } == true)
    }

    /// What the designer offers follows the driver, and an error in a trigger is found between the `GO` lines.
    @Test func aSQLServerTableIsDesigned() async throws {
        var driver = ServerDriver()
        (driver.scripts, driver.capabilities, driver.dialect) = (SQLServerDriver(), SQLServerDriver().capabilities, .sqlServer)
        let store = store(driver)
        kept.append(store)
        let model = TableDesignModel(place: TablePlace(connection: "s", database: "app", schema: "shop", table: "orders"), store: store)
        model.loadIfNeeded()
        await waitFor { model.phase == .ready }
        #expect(model.sources(0).contains(.identityByDefault) && !model.sources(0).contains(.identityAlways))
        #expect(model.isOrdered("clustered") && !model.isOrdered("nonclustered columnstore"))
        let start = try #require(model.design[1])
        model.type("nvarchar(max)", in: .type, of: 1, from: start)
        #expect(!model.preview.sql.isEmpty && model.preview.note == nil)
        model.type("20", in: .length, of: 1, from: try #require(model.design[1]))
        #expect(model.design[1]?.type == "nvarchar(20)")
        model.type("varchar", in: .type, of: 1, from: .init(name: "note", type: "int"))
        #expect(model.design[1]?.type == "varchar(255)")

        model.page = .triggers
        model.addTrigger()
        let text = "CREATE TRIGGER shop.new_trigger ON shop.orders AFTER INSERT AS\nBEGIN\n    SET NOCOUNT ON;\nEND"
        #expect(model.design[trigger: 0]?.definition == text)
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        let review = try #require(shown)
        #expect(review.script.sql.hasPrefix("BEGIN TRANSACTION\nGO\n") && review.script.sql.hasSuffix("\nGO\nCOMMIT\nGO\n"))
        let place = try #require(review.script.statements.firstIndex(of: text))
        let failure = DatabaseError(kind: .query, message: "no", position: review.script.position(8, inStatement: place))
        driver.state.withLock { $0.failure = failure }
        review.run()
        await waitFor { review.failure != nil }
        review.cancel()
        #expect(model.mark?.text == text && model.mark?.message == "no")

        // A body's last semicolon is sent, and the text is still found.
        model.edit { $0[trigger: 0]?.definition = text + ";" }
        model.review()
        let second = try #require(shown)
        #expect(second !== review && second.script.statements.contains(text + ";"))
        second.run()
        await waitFor { second.failure != nil }
        second.cancel()
        #expect(model.mark?.text == text + ";")

        // What the driver warns of is in the review, and a table it cannot change says so at once.
        driver.state.withLock {
            $0.table = TableDescription(columns: [.init(name: "note", type: "nvarchar(20)")])
            $0.table?.fixedReason = "It is in memory."
        }
        model.edit { $0 = TableDesign(editing: $0.table, TableDescription(columns: [.init(name: "note", type: "nvarchar(20)")])) }
        model.edit { $0[0]?.type = "varchar(20)" }
        model.review()
        #expect(try #require(shown).warnings.count == 1)
        model.edit { $0[0]?.type = "nvarchar(20)" }
        model.load()
        await waitFor { model.phase == .ready }
        #expect(model.problem == "It is in memory.")
    }

    /// The sheet is gone once the statements ran: the tab says they did, and
    /// the trigger being written is still the one in view.
    @Test func whatWasSavedStaysInViewAndSaysSo() async throws {
        let model = await designing {
            $0.table?.triggers = [
                .init(name: "first", definition: "CREATE TRIGGER first BEFORE INSERT ON shop.orders"),
                .init(name: "touch", definition: "CREATE TRIGGER touch BEFORE INSERT ON shop.orders"),
            ]
        }
        model.page = .triggers
        model.pickedTriggers = [1]
        model.definition(ofTrigger: 1).wrappedValue = "CREATE TRIGGER touch AFTER INSERT ON shop.orders"
        #expect(model.applied == nil)
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        // What the server has after: the same triggers, in another order.
        let state = try #require(kept.last?.registry.driver("server") as? ServerDriver).state
        state.withLock {
            var next = $0.table
            next?.triggers = [
                .init(name: "touch", definition: "CREATE TRIGGER touch AFTER INSERT ON shop.orders"),
                .init(name: "first", definition: "CREATE TRIGGER first BEFORE INSERT ON shop.orders"),
            ]
            $0.next = next
        }
        try #require(shown).run()
        await waitFor { model.applied != nil && model.phase == .ready }
        #expect(model.applied == "The changes were saved to the database." && !model.isEdited)
        #expect(model.page == .triggers && model.pickedTrigger?.value.name == "touch" && model.pickedTriggers == [0])

        model.edit { $0.comment = "x" }
        #expect(model.applied == nil)
    }
}
