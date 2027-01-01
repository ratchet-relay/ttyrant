import AppKit
import DatabaseDriver
import Foundation
import os
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// A server with one view, `late`, whose query is what was last saved, in
/// capitals, as a real one writes it its own way.
private struct ViewServer: DatabaseDriver {
    struct State {
        var query = "SELECT 1"
        var ran: [String] = []
        var explained: [String] = []
        var schemas: [String] = []
        var open = 0
        var connects = 0
        var failure: DatabaseError?
        /// What the connection says of a new view.
        var warning: String?
        var waits = false
        var canSetSchema = true
        var sessionSchema: String?
        /// The database a `USE` went to.
        var movesTo: String?
    }
    let id = "views"
    let name = "Views"
    let dialect = SQLDialect(keywords: ["create", "select"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    var capabilities: DriverCapabilities {
        DriverCapabilities(replaceableKinds: [.view], planning: PlanSupport(parameters: .anyValue), canSetSchema: state.withLock(\.canSetSchema))
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        kind == .view || kind == .materializedView ? "create \(name)" : nil
    }
    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        state.withLock { ($0.open, $0.connects) = ($0.open + 1, $0.connects + 1) }
        return Connection(database: settings["db"] ?? "app", server: self)
    }

    struct Connection: DatabaseConnection {
        let summary = "Views"
        let database: String?
        let server: ViewServer
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            while server.state.withLock({ $0.waits }) { try? await Task.sleep(for: .milliseconds(5)) }
            try server.state.withLock {
                if let failure = $0.failure { throw failure }
                $0.ran.append(sql)
                if sql.hasPrefix("REPLACE\n") { $0.query = sql.split(separator: "\n")[1].uppercased() }
            }
            return []
        }
        func cancel() {
            server.state.withLock { ($0.waits, $0.failure) = (false, DatabaseError(kind: .canceled, message: "stopped")) }
        }
        func databases() async throws -> [String] { ["app", "other"] }
        func currentSchema() async -> String? { server.state.withLock(\.sessionSchema) }
        func currentDatabase() async -> String? { server.state.withLock(\.movesTo) ?? database }
        func setSchema(_ name: String) async throws { server.state.withLock { $0.schemas.append(name) } }
        func catalog() async throws -> [CatalogNode] { [] }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func viewDefinition(of view: CatalogObject) async throws -> ViewDefinition {
            ViewDefinition(head: "REPLACE", query: server.state.withLock { $0.query }, tail: "CHECKED")
        }
        func restrict(to limits: ReadLimits) async throws {}
        func setSchemas(_ names: [String]) async throws {}
        func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan {
            server.state.withLock { $0.explained.append(sql) }
            throw DatabaseError(kind: .query, message: "no plan")
        }
        func warning(creating object: CatalogObject) async throws -> String? {
            server.state.withLock { $0.warning.map { "\(object.kind.rawValue) \(object.name): \($0)" } }
        }
        func close() async { server.state.withLock { $0.open -= 1 } }
    }
}

@MainActor
@Suite final class ViewTabTests {
    private let server = ViewServer()
    private let store: ConnectionStore
    private let app: AppDelegate
    private let controller: TerminalWindowController
    private let late = CatalogObject(kind: .view, schema: "shop", name: "late")

    init() {
        store = ConnectionStore(registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "views", values: ["db": "app"]))
        app = AppDelegate(connections: store)
        controller = TerminalWindowController(app: app)
    }

    private func waitFor(_ location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: location)
    }

    private var ran: [String] { server.state.withLock(\.ran) }

    private func type(_ text: String, in pane: QueryPane) {
        let editor = pane.keyView as! NSTextView
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }

    private func model(
        _ tab: ViewTab, text: String
    ) throws -> ViewSaveModel {
        ViewSaveModel(
            tab: tab, connection: "s", database: "app", schema: "shop",
            query: try QueryText.viewQuery(text, dialect: server.dialect), text: text, driver: server, store: store)
    }

    private func editing(_ query: String = "SELECT 1") -> ViewTab {
        ViewTab(
            name: "late", database: "app", schema: "shop",
            definition: ViewDefinition(head: "REPLACE", query: query, tail: "CHECKED"))
    }

    // MARK: What a view is made of

    @Test func aViewIsOneQuery() throws {
        func query(_ text: String) throws -> String { try QueryText.viewQuery(text, dialect: server.dialect) }
        #expect(try query(" -- why\nselect ';' ;\n-- done") == "-- why\nselect ';'")
        #expect(try query("(select 1) union (select 2)") == "(select 1) union (select 2)")
        for bad in ["", "-- nothing", ";", "select 1; drop table orders", "create view x as select 1"] {
            #expect(throws: DatabaseError.self) { try query(bad) }
        }
    }

    /// All of it or nothing, and what it had comes back before the end.
    @Test func aRecreatedViewIsOneTransaction() {
        let definition = ViewDefinition(
            head: "CREATE m AS", query: "", recreation: .init(drop: "DROP m", restore: ["CREATE INDEX i", "GRANT x"]))
        #expect(definition.statement(with: "select 1 -- why")
            == "BEGIN;\nDROP m;\nCREATE m AS\nselect 1 -- why\n;\nCREATE INDEX i;\nGRANT x;\nCOMMIT;\n")
    }

    @Test func aBatchSeparatorIsNoPartOfAQuery() throws {
        for text in ["select 1\nGO", "select 1\ngo\ndrop table t"] {
            #expect(throws: DatabaseError.self) { try QueryText.viewQuery(text, dialect: .sqlServer) }
        }
        #expect(try QueryText.viewQuery("select '\nGO\n' a", dialect: .sqlServer) == "select '\nGO\n' a")
    }

    // MARK: Saving

    @Test func aNewViewNeedsOnlyAName() async throws {
        let model = try model(ViewTab(database: "app", schema: "shop"), text: "select 1; -- mine")
        #expect(model.phase == .asking && !model.showsProblems && model.canMaterialize && model.place == "In app.shop on S")
        model.name = "  "
        model.save()
        #expect(model.phase == .asking && model.showsProblems && model.nameProblem != nil && ran.isEmpty)
        #expect(model.action == "Save" && model.sql == nil)
        model.name = " late "
        #expect(model.sql == "CREATE VIEW shop.late AS\nselect 1\n;\n")
        var saved: [ViewTab] = []
        var closed = 0
        model.onSaved = { saved.append($0) }
        model.onClose = { closed += 1 }
        model.save()
        model.save()
        await waitFor { closed == 1 && saved.count == 1 }
        #expect(ran == ["CREATE VIEW shop.late AS\nselect 1\n;\n"])
        // Unqualified names mean what they did in the tab.
        #expect(server.state.withLock(\.schemas) == ["shop"])
        #expect(saved.first == editing())
        await waitFor { server.state.withLock(\.open) == 0 }
    }

    @Test func aRefusalStaysOnTheSheet() async throws {
        let model = try model(ViewTab(database: "app", schema: "shop"), text: "select 1")
        server.state.withLock { $0.failure = DatabaseError(kind: .query, message: "“late” already exists") }
        model.name = "late"
        model.onClose = { Issue.record("closed") }
        model.save()
        await waitFor { model.failure == "“late” already exists" }
        #expect(model.canSave && model.name == "late")
    }

    @Test func anEditShowsWhatItRunsAndKeepsTheRest() async throws {
        let model = try model(editing(), text: "SELECT 2")
        // There at once, and nothing is read before the user saves.
        model.readIfNeeded()
        #expect(model.canSave && server.state.withLock(\.open) == 0)
        #expect(!model.isOutdated && model.changes.lines.isEmpty && model.action == "Save")
        #expect(model.sql == "REPLACE\nSELECT 2\nCHECKED\n;\n")
        #expect(!model.canMaterialize && ran.isEmpty)
        var saved: ViewTab?
        model.onSaved = { saved = $0 }
        model.save()
        await waitFor { saved != nil }
        #expect(ran == ["REPLACE\nSELECT 2\nCHECKED\n;\n"])
        #expect(saved == editing("SELECT 2"))
    }

    /// The one who saves sees what is there now, not what the tab had.
    @Test func aViewSomebodyElseChangedIsShownAsItIs() async throws {
        server.state.withLock { $0.query = "THEIRS" }
        let model = try model(editing(), text: "SELECT 2")
        model.readIfNeeded()
        #expect(!model.isOutdated)
        model.save()
        await waitFor { model.isOutdated && model.phase == .asking }
        #expect(ran.isEmpty && model.changes.lines.map(\.text) == ["Line 1", "THEIRS", "SELECT 2"])
        // And again while the sheet is open.
        server.state.withLock { $0.query = "THEIRS TOO" }
        model.save()
        await waitFor { model.changes.lines.map(\.text) == ["Line 1", "THEIRS TOO", "SELECT 2"] && model.phase == .asking }
        #expect(ran.isEmpty)
        model.save()
        await waitFor { ran.count == 1 }
    }

    /// The tab could not read it after the last save: there is nothing to make the statement from.
    @Test func aViewWhoseDefinitionIsNotKnownIsReadFirst() async throws {
        let model = try model(ViewTab(name: "late", database: "app", schema: "shop"), text: "SELECT 2")
        #expect(model.phase == .reading && model.sql == nil && !model.canSave)
        model.readIfNeeded()
        await waitFor { model.phase == .asking }
        #expect(model.canSave && model.isOutdated && model.sql == "REPLACE\nSELECT 2\nCHECKED\n;\n")
    }

    @Test func aNewViewAsksAboutAWarningAndAChangedOneDoesNot() async throws {
        server.state.withLock { $0.warning = "reader@% reads it." }
        let change = try model(editing(), text: "SELECT 2")
        var saves = 0
        change.confirm = { _, _ in
            Issue.record("asked")
            return false
        }
        change.onSaved = { _ in saves += 1 }
        change.save()
        await waitFor { saves == 1 }
        server.state.withLock { $0.ran = [] }

        let new = try model(ViewTab(), text: "select 1")
        new.name = " fresh "
        var (asked, closed) = ([String](), 0)
        new.confirm = {
            asked.append("\($0) \($1)")
            // No, then yes.
            return asked.count > 1
        }
        new.onClose = { closed += 1 }
        new.onSaved = { _ in saves += 1 }
        new.save()
        await waitFor { asked.count == 1 && new.phase == .asking }
        #expect(asked == ["Create “fresh”? view fresh: reader@% reads it."])
        #expect(ran.isEmpty && closed == 0 && new.failure == nil)
        new.save()
        await waitFor { saves == 2 }
        #expect(asked.count == 2 && closed == 1 && ran == ["CREATE VIEW shop.fresh AS\nselect 1\n;\n"])
    }

    /// The tab was moved to a connection it has not asked yet.
    @Test func aNewViewWhosePlaceIsNotKnownGoesWhereTheServerPutsIt() async throws {
        server.state.withLock { $0.sessionSchema = "public" }
        let model = ViewSaveModel(
            tab: ViewTab(), connection: "s", database: nil, schema: nil, query: "select 1", text: "select 1", driver: server, store: store)
        model.name = "late"
        #expect(model.sql == nil && !model.canSave)
        model.readIfNeeded()
        await waitFor { model.canSave }
        #expect(model.sql == "CREATE VIEW public.late AS\nselect 1\n;\n" && model.place == "In app.public on S")
        var saved: ViewTab?
        model.onSaved = { saved = $0 }
        model.save()
        await waitFor { saved != nil }
        #expect(saved?.schema == "public" && saved?.database == "app")
    }

    @Test func aNewViewMovedToAnotherConnectionLearnsItsSchema() async throws {
        defer { controller.window?.close() }
        store.save(SavedConnection(id: "t", name: "T", driver: "views", values: ["db": "app"]))
        server.state.withLock { $0.sessionSchema = "public" }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        let before = server.state.withLock(\.connects)
        pane.choose(connection: "t")
        await waitFor { pane.savedConnectionID == "t" && server.state.withLock(\.connects) > before }
        #expect(ran.isEmpty)
    }

    @Test func aSaveCanBeStopped() async throws {
        server.state.withLock { $0.waits = true }
        let model = try model(ViewTab(database: "app", schema: "shop"), text: "select 1")
        model.name = "late"
        var closed = 0
        model.onClose = { closed += 1 }
        model.onSaved = { _ in Issue.record("saved") }
        model.save()
        await waitFor { model.phase == .running }
        model.cancel()
        #expect(model.phase == .stopping && closed == 0)
        await waitFor { closed == 1 }
        #expect(ran.isEmpty)
    }

    /// The database counts from the start of the statement, and the user sees only the query.
    @Test func anErrorIsMarkedInTheQuery() async throws {
        defer { controller.window?.close() }
        controller.editView("s", database: "app", late)
        await waitFor { controller.activePane is QueryPane }
        let pane = try #require(controller.activePane as? QueryPane)
        let editor = try #require(pane.keyView as? CodeTextView)
        type("-- all\nSELECT 1, nope", in: pane)
        for (statement, marked) in [("nope", ["nope"]), ("CHECKED", [])] as [(String, [String])] {
            let sql = "REPLACE\n-- all\nSELECT 1, nope\nCHECKED\n;\n"
            let position = sql.unicodeScalars.distance(from: sql.startIndex, to: try #require(sql.range(of: statement)).lowerBound) + 1
            server.state.withLock { $0.failure = DatabaseError(kind: .query, message: "Invalid", position: position) }
            controller.saveActiveQuery()
            let model = try #require(controller.window?.attachedSheet?.shownDialog(ViewSaveSheet.self)?.model)
            await waitFor { model.canSave }
            model.save()
            await waitFor { model.failure == "Invalid" }
            // The dialog has all of it, and marks also what is not in the editor.
            #expect(model.mark.map { (sql as NSString).substring(with: $0) } == statement && model.sql == sql)
            #expect(editor.problems.shown.map { (editor.string as NSString).substring(with: $0.range) } == marked)
            model.cancel()
        }
        // Saved, it has nothing wrong.
        editor.setProblems([CodeProblem(range: NSRange(location: 0, length: 2), message: "old", version: editor.version)], from: "run")
        server.state.withLock { $0.failure = nil }
        controller.saveActiveQuery()
        let model = try #require(controller.window?.attachedSheet?.shownDialog(ViewSaveSheet.self)?.model)
        await waitFor { model.canSave }
        model.save()
        await waitFor { !pane.isEdited }
        #expect(editor.problems.shown.isEmpty)
    }

    @Test func aViewAsItsAuthorWroteItIsNotFormatted() {
        #expect(ViewDefinition(head: "", query: "select  a\n  from t", isAsWritten: true).text(.sqlServer) == "select  a\n  from t")
        #expect(ViewDefinition(head: "", query: "select a from t").text(.sqlServer) != "select a from t")
    }

    /// What goes around it is saved with the tab, and a tab of an older version has none.
    @Test func aDefinitionIsSavedWhole() throws {
        let definition = ViewDefinition(head: "H", query: "q", opening: "BEGIN;\nGO\n", closing: "GO\nCOMMIT;\n")
        #expect(definition.statement(with: "x") == "BEGIN;\nGO\nH\nx\n;\nGO\nCOMMIT;\n")
        #expect(try JSONDecoder().decode(ViewDefinition.self, from: JSONEncoder().encode(definition)) == definition)
        #expect(try JSONDecoder().decode(ViewDefinition.self, from: Data(#"{"head":"H","query":"q","tail":""}"#.utf8)).opening == nil)
    }

    /// It cannot change a session's schema, and says so with an error. The view still goes where New View was chosen.
    @Test func aServerWithAFixedSchemaIsNotAskedToChangeIt() async throws {
        defer { controller.window?.close() }
        server.state.withLock { $0.canSetSchema = false }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        type("select 1", in: pane)
        controller.saveActiveQuery()
        let model = try #require(controller.window?.attachedSheet?.shownDialog(ViewSaveSheet.self)?.model)
        model.name = "late"
        model.save()
        await waitFor { pane.title == "late" }
        #expect(ran == ["CREATE VIEW shop.late AS\nselect 1\n;\n"] && server.state.withLock(\.schemas).isEmpty)
    }

    @Test func aNewViewMovedToAnotherDatabaseForgetsItsSchema() async throws {
        defer { controller.window?.close() }
        server.state.withLock { $0.canSetSchema = false }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        pane.choose(database: "other")
        await waitFor { pane.database == "other" }
        #expect(pane.viewTab != nil && pane.viewTab?.schema == nil)
    }

    /// The session cannot be put in the view's schema, so the names of a query can mean something else there.
    @Test func aSchemaTheTabDoesNotLookInIsWarnedAbout() async throws {
        server.state.withLock { ($0.canSetSchema, $0.sessionSchema) = (false, "dbo") }
        for tab in [ViewTab(database: "app", schema: "shop"), editing()] {
            let model = try model(tab, text: "select 1")
            model.readIfNeeded()
            await waitFor { model.schemaWarning?.contains("“shop”") == true && model.schemaWarning?.contains("“dbo”") == true }
        }
        #expect(ViewTab.schemaWarning("dbo", session: "dbo", server) == nil && ViewTab.schemaWarning("shop", session: nil, server) == nil)
        server.state.withLock { $0.canSetSchema = true }
        #expect(ViewTab.schemaWarning("shop", session: "dbo", server) == nil)
    }

    @Test func aRunSaysThatTheViewLooksInAnotherSchema() async throws {
        defer { controller.window?.close() }
        server.state.withLock { ($0.canSetSchema, $0.sessionSchema) = (false, "dbo") }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        type("select 1", in: pane)
        pane.run()
        let shown = try #require(pane.viewRunTab)
        await waitFor { shown.footer.stringValue.contains("“shop”") && !shown.isBusy }
        // Edited, it is no longer about the view.
        type("select 2", in: shown)
        shown.run()
        await waitFor { ran == ["select 1", "select 2"] && !shown.isBusy }
        #expect(!shown.footer.stringValue.contains("“shop”"))
    }

    // MARK: Running

    private var queryPanes: [QueryPane] { controller.layout.panes.compactMap { controller.pane($0) as? QueryPane } }

    @Test func aViewRunsInATabOfItsOwn() async throws {
        defer { controller.window?.close() }
        controller.editView("s", database: "app", late)
        await waitFor { controller.activePane is QueryPane }
        let pane = try #require(controller.activePane as? QueryPane)
        type("SELECT 2", in: pane)
        pane.run()
        let shown = try #require(pane.viewRunTab)
        #expect(controller.activePane === shown && shown.viewTab == nil && !pane.isBusy)
        await waitFor { ran == ["SELECT 2"] && !shown.isBusy }
        // It is the app's text: nothing to save of it, and the view keeps its change.
        #expect(!shown.isEdited && shown.database == "app" && shown.schema == "shop" && pane.isEdited)

        // Again in the same one, with what the view's tab has now.
        type("SELECT 3", in: pane)
        pane.run()
        #expect(pane.viewRunTab === shown && (shown.keyView as? NSTextView)?.string == "SELECT 3" && !shown.isEdited)
        await waitFor { ran == ["SELECT 2", "SELECT 3"] && !shown.isBusy }
        #expect(queryPanes.count == 2)

        // The user's own text is left alone.
        type("SELECT mine", in: shown)
        pane.run()
        let other = try #require(pane.viewRunTab)
        #expect(other !== shown && (shown.keyView as? NSTextView)?.string == "SELECT mine" && queryPanes.count == 3)
        await waitFor { ran.count == 3 && !other.isBusy }
    }

    @Test func aViewDoesNotRunInATabThatIsBusy() async throws {
        defer { controller.window?.close() }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        type("select 1", in: pane)
        server.state.withLock { $0.waits = true }
        pane.run()
        let shown = try #require(pane.viewRunTab)
        #expect(shown.isBusy)
        pane.run()
        #expect(pane.viewRunTab !== shown)
        server.state.withLock { $0.waits = false }
        await waitFor { ran.count == 2 }
    }

    @Test func aViewIsExplainedInTheSameTabItRunsIn() async throws {
        defer { controller.window?.close() }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        type("-- why\nselect 1", in: pane)
        pane.explain()
        let shown = try #require(pane.viewRunTab)
        await waitFor { server.state.withLock(\.explained) == ["-- why\nselect 1"] && !shown.isBusy }
        #expect(ran.isEmpty)
        #expect(shown.status.isConnected && !pane.status.isConnected && store.live["s"] == ["app": 1])
        pane.run()
        #expect(pane.viewRunTab === shown)
        await waitFor { ran == ["-- why\nselect 1"] && !shown.isBusy }
        #expect(store.live["s"] == ["app": 1])
    }

    @Test func whatIsNoQueryOpensNoTab() throws {
        defer { controller.window?.close() }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        type("select 1; drop table t", in: pane)
        pane.run()
        #expect(pane.viewRunTab == nil && queryPanes.count == 1 && pane.footer.stringValue.contains("one query"))
    }

    /// What saving changes is under the editor once there is a view to change, and never any results.
    @Test func onlyAViewThereIsShowsItsChanges() async throws {
        defer { controller.window?.close() }
        func changes(_ pane: QueryPane) -> DefinitionChanges? {
            func find(_ view: NSView) -> DefinitionChanges? {
                (view as? NSHostingView<DefinitionChanges>)?.rootView ?? view.subviews.lazy.compactMap(find).first
            }
            return find(pane.view)
        }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        type("select 1", in: pane)
        #expect(changes(pane) == nil && !pane.grid.scrollView.isDescendant(of: pane.view) && pane.footer.isDescendant(of: pane.view))
        controller.saveActiveQuery()
        let model = try #require(controller.window?.attachedSheet?.shownDialog(ViewSaveSheet.self)?.model)
        model.name = "late"
        model.save()
        await waitFor { pane.title == "late" }
        #expect(changes(pane)?.original == "select 1" && changes(pane)?.text == "select 1")
        type("select 2", in: pane)
        #expect(changes(pane)?.original == "select 1" && changes(pane)?.text == "select 2")
        // The editor has not been squeezed out by it.
        let split = try #require(pane.keyView.enclosingScrollView?.superview?.superview as? NSSplitView)
        split.layoutSubtreeIfNeeded()
        #expect(split.subviews.count == 2 && split.subviews.allSatisfy { $0.frame.height > 100 })
    }

    // MARK: The tab

    @Test func aNewViewIsAQueryTabThatIsSavedAsAView() async throws {
        defer { controller.window?.close() }
        var asked: [String] = []
        controller.queryPrompts.discardDesign = { asked.append($0); return false }
        controller.newTab(directory: nil)
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        #expect(pane.title == "New view" && !pane.isEdited && pane.offerToSave(controller.queryPrompts))
        type("select 1", in: pane)
        #expect(pane.title == "• New view" && !pane.offerToSave(controller.queryPrompts) && asked == ["New view"])

        controller.saveActiveQuery()
        let sheet = try #require(controller.window?.attachedSheet)
        #expect(pane.isSavingView)
        let model = try #require(sheet.shownDialog(ViewSaveSheet.self)?.model)
        model.name = "late"
        model.save()
        await waitFor { pane.title == "late" }
        #expect(!pane.isEdited && !pane.isSavingView && pane.connectionPicker.isHidden)
        #expect(controller.window?.attachedSheet == nil && pane.viewTab?.head == "REPLACE")
        #expect(ran == ["CREATE VIEW shop.late AS\nselect 1\n;\n"])
        // It is the view's tab now, not opened again by Edit View.
        #expect(controller.reveal(view: late, database: "app", on: "s"))

        // Emptied it has nothing to save, and typed in it does.
        type("select 2", in: pane)
        #expect(pane.title == "• late" && pane.isEdited)
    }

    @Test func aMaterializedViewKeepsItsTab() async throws {
        defer { controller.window?.close() }
        controller.newView("s", database: "app", schema: "shop", isMaterialized: true)
        let pane = try #require(controller.activePane as? QueryPane)
        type("select 1", in: pane)
        controller.saveActiveQuery()
        let sheet = try #require(controller.window?.attachedSheet)
        let model = try #require(sheet.shownDialog(ViewSaveSheet.self)?.model)
        #expect(model.isMaterialized && model.action == "Save")
        #expect(pane.viewTab?.head == "CREATE MATERIALIZED VIEW (named when you save) AS")
        model.name = "sums"
        model.save()
        await waitFor { pane.title == "sums" }
        #expect(ran == ["CREATE MATERIALIZED VIEW shop.sums AS\nselect 1\n;\n"] && !pane.isEdited)
        #expect(pane.viewTab?.isMaterialized == true && pane.viewTab?.definition != nil && pane.connectionPicker.isHidden)
        // Saved again it is no new one.
        type("select 2", in: pane)
        controller.saveActiveQuery()
        let again = try #require(controller.window?.attachedSheet)
        let changing = try #require(again.shownDialog(ViewSaveSheet.self)?.model)
        #expect(!changing.isNew && changing.action == "Drop and Recreate")
        changing.cancel()
    }

    /// Typing the whole statement is an easy mistake, so it is said in the way.
    @Test func aWholeStatementIsRefusedWhereItIsSeen() throws {
        defer { controller.window?.close() }
        controller.newView("s", database: "app", schema: "shop")
        let pane = try #require(controller.activePane as? QueryPane)
        var refusals: [String] = []
        pane.refuseView = { refusals.append($0) }
        let editor = try #require(pane.keyView as? CodeTextView)
        let label = try #require(editor.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(!label.isHidden && label.stringValue == editor.placeholder)
        #expect(pane.viewTab?.head == "CREATE VIEW (named when you save) AS")
        type("create view late as select 1", in: pane)
        #expect(label.isHidden)
        controller.saveActiveQuery()
        #expect(refusals.count == 1 && refusals[0].contains("only the view's query"))
        #expect(!pane.isSavingView && controller.window?.attachedSheet == nil)
    }

    @Test func editingAViewOpensItsQueryOnce() async throws {
        defer { controller.window?.close() }
        controller.editView("s", database: "app", late)
        controller.editView("s", database: "app", late)
        await waitFor { controller.activePane is QueryPane }
        try? await Task.sleep(for: .milliseconds(50))
        controller.editView("s", database: "app", late)
        let panes = controller.layout.panes.compactMap { controller.pane($0) as? QueryPane }
        #expect(panes.count == 1)
        let pane = try #require(panes.first)
        #expect((pane.keyView as? NSTextView)?.string == "SELECT 1" && pane.title == "late" && !pane.isEdited)
        #expect(pane.viewTab == editing() && pane.connectionPicker.isHidden && pane.databasePicker.isHidden)
    }

    @Test func readingAViewAgainDropsTheEdits() async throws {
        let settings = ["connection": "s", "database": "app", "text": "SELECT 1"].merging(editing().settings(unedited: "SELECT 1")) { $1 }
        let pane = QueryPane(settings: settings, appearance: Appearance(), connections: store)
        let editor = pane.keyView as! NSTextView
        type("SELECT 2", in: pane)
        server.state.withLock { $0.query = "THEIRS" }
        var asked: [String] = []
        pane.confirmReload = { asked.append($0); return false }
        pane.reloadView()
        #expect(asked == ["Discard the changes to “late”?"] && editor.string == "SELECT 2")
        pane.confirmReload = { _ in true }
        pane.reloadView()
        await waitFor { editor.string == "THEIRS" }
        #expect(!pane.isEdited && pane.viewTab == editing("THEIRS"))
        // What is typed while it reads is kept.
        pane.reloadView()
        type("SELECT 3", in: pane)
        await waitFor { server.state.withLock(\.open) == 0 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(editor.string == "SELECT 3" && pane.isEdited)
    }

    @Test func startingANewViewOverEmptiesIt() {
        let settings = ["connection": "s", "text": ""].merging(ViewTab(database: "app").settings(unedited: nil)) { $1 }
        let pane = QueryPane(settings: settings, appearance: Appearance(), connections: store)
        type("select 1", in: pane)
        pane.confirmReload = { _ in true }
        pane.reloadView()
        #expect((pane.keyView as? NSTextView)?.string == "" && !pane.isEdited && !pane.connectionPicker.isHidden)
    }

    /// With its edits, and what it needs to save them.
    @Test func aTabComesBackAsItWas() throws {
        let tab = editing()
        let settings = ["connection": "s", "database": "app", "text": "SELECT 1"].merging(tab.settings(unedited: "SELECT 1")) { $1 }
        let pane = QueryPane(settings: settings, appearance: Appearance(), connections: store)
        type("SELECT 2", in: pane)
        let again = QueryPane(settings: try #require(pane.savedSettings), appearance: Appearance(), connections: store)
        #expect(again.viewTab == tab && again.isEdited && again.title == "• late")
        type("SELECT 1", in: again)
        #expect(!again.isEdited)
    }
}
