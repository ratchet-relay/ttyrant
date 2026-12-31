import AppKit
import DatabaseDriver
import Foundation
import os
import PostgresDriver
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
        /// Definitions by signature.
        var routines = ["a int": "CREATE FUNCTION shop.sum(a int) one"]
        var warnings: [String] = []
        var ran: [String] = []
        var prepared = 0
        var refusal: DatabaseError?
        var failure: DatabaseError?
        /// What running does.
        var next: [String: String]?
        var open = 0
        var isEncrypted = false
    }
    let id = "server"
    let name = "Server"
    var dialect = SQLDialect(keywords: [])
    let connectionFields: [ConnectionField] = []
    let databaseField: String? = "db"
    var isAtomic = true
    /// Whether a plain `CREATE` is sent as `CREATE OR ALTER`.
    var replaces = false
    var capabilities: DriverCapabilities {
        DriverCapabilities(hasTransactionalDDL: isAtomic, canEditRoutines: true, hasOverloads: isAtomic)
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        "CREATE \(kind.rawValue.uppercased()) \(name)() x;\n"
    }
    func script(changing routine: CatalogObject, to definition: String) -> TableScript {
        script(creatingRoutine: replaces ? definition.replacingOccurrences(of: "CREATE ", with: "CREATE OR ALTER ") : definition)
    }
    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        state.withLock { $0.open += 1 }
        return Connection(state: state)
    }

    struct Connection: DatabaseConnection {
        let summary = "Server"
        let state: OSAllocatedUnfairLock<State>
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            try state.withLock {
                $0.ran.append(sql)
                if let failure = $0.failure { throw failure }
                if let next = $0.next { $0.routines = next }
                return []
            }
        }
        func cancel() {}
        func databases() async throws -> [String] { ["app"] }
        func currentSchema() async -> String? { "home" }
        func catalog() async throws -> [CatalogNode] {
            let signatures = state.withLock { $0.routines.keys.sorted() }
            return [CatalogNode(name: "shop", kind: "schema", children: signatures.map {
                CatalogNode(name: "sum", kind: "function", signature: $0)
            })]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { try await routine(object).sql }
        func routine(_ object: CatalogObject) async throws -> RoutineDefinition {
            try state.withLock {
                if $0.isEncrypted { throw DatabaseError(kind: .query, message: "It is encrypted.") }
                guard let sql = $0.routines[object.signature ?? ""] else {
                    throw DatabaseError(kind: .query, message: "There is no function.")
                }
                return RoutineDefinition(sql: sql, warnings: $0.warnings)
            }
        }
        func prepare(
            changing routine: CatalogObject, from original: RoutineDefinition, to definition: String
        ) async throws {
            try state.withLock {
                $0.prepared += 1
                if let refusal = $0.refusal { throw refusal }
            }
        }
        func close() async { state.withLock { $0.open -= 1 } }
    }
}

/// Remembers which fields got the keyboard, by their text. SwiftUI has one field editor for
/// all windows, so another test's window can take it away again at once.
private final class FieldWindow: NSWindow {
    private(set) var fields: [String] = []

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let isDone = super.makeFirstResponder(responder)
        if isDone, let field = responder as? NSTextField { fields.append(field.stringValue) }
        return isDone
    }
}

@MainActor
@Suite final class RoutineTests {
    private var kept: [ConnectionStore] = []
    private static let place = RoutinePlace(
        connection: "s", database: "app", routine: CatalogObject(kind: .function, schema: "shop", name: "sum", signature: "a int"))

    private func waitFor(_ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    private func store(_ driver: ServerDriver) -> ConnectionStore {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "server", values: [:]))
        kept.append(store)
        return store
    }

    private func loaded(_ driver: ServerDriver) async -> RoutineModel {
        let model = RoutineModel(place: Self.place, store: store(driver))
        model.loadIfNeeded()
        await waitFor { model.phase == .ready }
        #expect(!model.isEdited)
        return model
    }

    private func review(_ model: RoutineModel) throws -> TableDesignReview {
        var shown: TableDesignReview?
        model.onReview = { shown = $0 }
        model.review()
        return try #require(shown)
    }

    /// The server will not give it back, so the text here is all there is.
    @Test func whatCannotBeReadBackStaysInTheTab() async throws {
        let driver = ServerDriver()
        let model = await loaded(driver)
        model.text = "CREATE FUNCTION shop.sum(a int) hidden"
        let review = try review(model)
        // Encrypted by the statement itself.
        let perform = review.perform
        review.perform = { willSend in
            try await perform(willSend)
            driver.state.withLock { $0.isEncrypted = true }
        }
        review.run()
        await waitFor { model.notice?.isWarning == true }
        #expect(model.phase == .ready && model.text == "CREATE FUNCTION shop.sum(a int) hidden" && model.isEdited)
        #expect(model.notice?.text.contains("It is encrypted.") == true)
        var asked: [String] = []
        model.confirm = { question, _ in asked.append(question); return false }
        model.reload()
        #expect(asked.count == 1 && model.phase == .ready)

        // It can be read again, and is not what was sent: somebody else changed it.
        driver.state.withLock { ($0.isEncrypted, $0.routines) = (false, ["a int": "CREATE FUNCTION shop.sum(a int) theirs"]) }
        model.text = "CREATE FUNCTION shop.sum(a int) mine"
        let count = driver.state.withLock { $0.ran.count }
        let second = try self.review(model)
        second.run()
        await waitFor { second.failure?.contains("was changed after") == true }
        #expect(driver.state.withLock { $0.ran.count } == count)
        // What was sent itself is no change.
        driver.state.withLock { $0.routines = ["a int": "CREATE FUNCTION shop.sum(a int) hidden"] }
        second.run()
        await waitFor { driver.state.withLock { $0.ran.count } == count + 1 }
    }

    /// Without overloads it is the same one, and the panel knows it by its new arguments.
    @Test func newArgumentsAreTheTabsToo() async throws {
        let driver = ServerDriver(isAtomic: false)
        let model = await loaded(driver)
        model.text = "CREATE FUNCTION shop.sum(b text) two"
        driver.state.withLock { $0.next = ["b text": "CREATE FUNCTION shop.sum(b text) two"] }
        try review(model).run()
        await waitFor { model.notice != nil }
        #expect(model.phase == .ready && model.place.routine.signature == "b text" && !model.isEdited)
    }

    /// The catalog has it as it was first written, and the tab as it was typed.
    @Test func newArgumentsAreFoundUnderANameInAnotherCase() async throws {
        var driver = ServerDriver(isAtomic: false)
        driver.dialect = .sqlServer
        driver.state.withLock { ($0.routines, $0.next) = ([:], ["a int": "CREATE FUNCTION shop.sum(a int) one"]) }
        let model = newOne(driver).model
        model.text = "CREATE FUNCTION SHOP.Sum(a int) one"
        try review(model).run()
        await waitFor { model.notice != nil }
        #expect(model.notice?.isWarning == false && !model.isEdited)
        #expect(model.place.routine == CatalogObject(kind: .function, schema: "shop", name: "sum", signature: "a int"))

        model.text = "CREATE FUNCTION Shop.SUM(b text) two"
        driver.state.withLock { $0.next = ["b text": "CREATE FUNCTION shop.sum(b text) two"] }
        try review(model).run()
        await waitFor { model.notice != nil }
        #expect(model.notice?.isWarning == false && !model.isEdited)
        #expect(model.place.routine == CatalogObject(kind: .function, schema: "shop", name: "sum", signature: "b text"))
    }

    @Test func aBatchSeparatorIsRefused() async throws {
        var driver = ServerDriver()
        driver.dialect = .sqlServer
        let model = await loaded(driver)
        model.onReview = { _ in Issue.record("reviewed") }
        model.text = "CREATE FUNCTION shop.sum(a int) two\nGO"
        model.review()
        #expect(model.problem?.contains("GO") == true)
    }

    @Test func aNameInAnotherCaseIsLeftToTheDatabase() async throws {
        var driver = ServerDriver()
        driver.dialect = .sqlServer
        let model = await loaded(driver)
        model.text = "CREATE FUNCTION SHOP.Sum(a int) two"
        _ = try review(model)
        #expect(model.problem == nil)
        // It goes by the name it was read with.
        driver.state.withLock { $0.routines = ["a int": "CREATE FUNCTION Shop.SUM(a int) two"] }
        model.confirm = { _, _ in true }
        model.reload()
        await waitFor { model.phase == .ready && model.name == "SUM" }
        #expect(model.place.routine.schema == "Shop")
    }

    @Test func savingShowsTheSQLAndRunsItOnlyWhenTold() async throws {
        let driver = ServerDriver()
        driver.state.withLock { $0.warnings = ["careful"] }
        let model = await loaded(driver)
        model.text = "CREATE FUNCTION shop.sum(a int) two;\n"
        #expect(model.isEdited)
        let review = try review(model)
        #expect(review.script.sql == "BEGIN;\nCREATE FUNCTION shop.sum(a int) two;\nCOMMIT;\n")
        #expect(review.warnings == ["careful"] && review.noun == "function")
        #expect(driver.state.withLock { $0.ran.isEmpty && $0.prepared == 0 })
        driver.state.withLock { $0.next = ["a int": "CREATE FUNCTION shop.sum(a int) TWO"] }
        review.run()
        await waitFor { model.notice != nil }
        #expect(model.notice == .init(text: "The function was saved to the database."))
        #expect(model.text == "CREATE FUNCTION shop.sum(a int) TWO" && !model.isEdited)
        #expect(driver.state.withLock { $0.prepared } == 1)
        await waitFor { driver.state.withLock { $0.open } == 0 }
        model.text += " "
        #expect(model.notice == nil)
    }

    /// A comment or a string that began lines before still colors a line.
    @Test func theChangesAreColoredByLine() {
        let tokens = DefinitionChanges.tokens("select 1\n/* a\nb */ select", SQLDialect(keywords: ["select"]))
        #expect(tokens[1] == [
            .init(kind: .keyword, range: NSRange(location: 0, length: 6)), .init(kind: .number, range: NSRange(location: 7, length: 1)),
        ])
        #expect(tokens[2]?.map(\.kind) == [.comment] && tokens[3]?.map(\.kind) == [.comment, .keyword])
        #expect(tokens[3]?.last?.range == NSRange(location: 5, length: 6))
    }

    /// The bars of the two halves line up, whatever they say.
    @Test func theBarsAreEquallyTall() {
        func height(_ bar: EditorBar) -> CGFloat { NSHostingView(rootView: bar).fittingSize.height }
        let function = height(EditorBar(icon: .function, title: "Function", note: "Run by this trigger"))
        #expect(function > 0)
        #expect(height(EditorBar(icon: .plusMinus, title: "Changes")) == function)
        #expect(height(EditorBar(icon: .plusMinus, title: "Changes", added: 12, deleted: 3)) == function)
    }

    private func newOne(_ driver: ServerDriver) -> RoutinePane {
        let place = RoutinePlace(
            connection: "s", database: "app", routine: CatalogObject(kind: .function, schema: "shop", name: ""))
        let pane = RoutinePane(place: place, connections: store(driver), appearance: Appearance())
        pane.viewDidAttach()
        return pane
    }

    @Test func aNewFunctionIsReviewedThenEdited() async throws {
        let driver = ServerDriver()
        let pane = newOne(driver)
        let model = pane.model
        #expect(model.text == "CREATE FUNCTION shop.new_function() x;\n" && pane.title == "New function")
        #expect(model.canReview && !pane.hasUnappliedEdits && pane.savedSettings?["name"] == nil)
        // Its name is the statement's, which may be that of others.
        model.text = "CREATE FUNCTION shop.sum(b text) mine;"
        #expect(pane.title == "• sum")
        let review = try review(model)
        #expect(review.isNew && review.name == "sum" && review.script.statements == ["CREATE FUNCTION shop.sum(b text) mine"])

        driver.state.withLock { $0.failure = DatabaseError(kind: .query, message: "taken") }
        review.run()
        await waitFor { review.failure == "taken" }
        #expect(model.isNew && pane.hasUnappliedEdits)

        driver.state.withLock {
            $0.failure = nil
            $0.next = $0.routines.merging(["b text": "CREATE FUNCTION shop.sum(b text) MINE"]) { $1 }
        }
        review.run()
        await waitFor { model.notice != nil }
        #expect(model.notice == .init(text: "The function was created.") && !model.isNew && !model.isEdited)
        #expect(model.place.routine == CatalogObject(kind: .function, schema: "shop", name: "sum", signature: "b text"))
        #expect(model.text == "CREATE FUNCTION shop.sum(b text) MINE" && pane.savedSettings?["name"] == "sum")
    }

    @Test func aNewFunctionComesBackAsATemplate() throws {
        let pane = newOne(ServerDriver())
        pane.model.text = "select 1"
        pane.model.onReview = { _ in Issue.record("shown") }
        pane.review()
        #expect(pane.model.problem != nil && pane.title == "• New function")
        pane.model.confirm = { _, _ in true }
        pane.model.reload()
        #expect(!pane.hasUnappliedEdits && pane.model.problem == nil)
        let settings = try #require(pane.savedSettings)
        let again = try #require(RoutinePane(settings: settings, connections: kept.last, appearance: Appearance()))
        again.viewDidAttach()
        #expect(again.model.isNew && again.model.text == pane.model.text)
    }

    @Test func anotherNameOrKindIsRefused() async {
        let model = await loaded(ServerDriver())
        model.onReview = { _ in Issue.record("shown") }
        for text in ["CREATE FUNCTION shop.total(a int) x", "CREATE PROCEDURE shop.sum(a int) x", "CREATE FUNCTION other.sum(a int) x", ""] {
            model.text = text
            #expect(model.problem == nil)
            model.review()
            #expect(model.problem != nil, "\(text)")
        }
    }

    @Test func oneChangedMeanwhileIsNotWrittenOver() async throws {
        let driver = ServerDriver()
        let model = await loaded(driver)
        model.text += " mine"
        let review = try review(model)
        driver.state.withLock { $0.routines["a int"] = "theirs" }
        review.run()
        await waitFor { review.failure != nil }
        #expect(review.failure?.contains("The function was changed") == true)
        #expect(driver.state.withLock { $0.ran.isEmpty } && model.isEdited)
    }

    @Test func otherArgumentsMakeAnotherFunction() async throws {
        let driver = ServerDriver()
        let model = await loaded(driver)
        model.text = "CREATE FUNCTION shop.sum(a text) two"
        driver.state.withLock { $0.next = $0.routines.merging(["a text": "CREATE FUNCTION shop.sum(a text) two"]) { $1 } }
        try review(model).run()
        await waitFor { model.notice != nil }
        #expect(model.notice?.isWarning == true && model.notice?.text.contains("sum(a int), is still there") == true)
        #expect(model.place.routine.signature == "a text" && !model.isEdited)

        // The arguments of one there is: that one was changed, not this.
        model.text = "CREATE FUNCTION shop.sum(a int) three"
        driver.state.withLock { $0.next?["a int"] = "CREATE FUNCTION shop.sum(a int) three" }
        try review(model).run()
        await waitFor { model.notice != nil }
        #expect(model.notice?.isWarning == true && model.notice?.text.contains("reads as it did before") == true)
    }

    /// Where it is dropped and made again: what the server would not take is
    /// refused first, and a text that did not make it is not lost.
    @Test func aFailureNeverLosesTheText() async throws {
        let driver = ServerDriver(isAtomic: false)
        let model = await loaded(driver)
        let mine = "CREATE FUNCTION shop.sum(a int) mine"
        model.text = mine
        driver.state.withLock { $0.refusal = DatabaseError(kind: .query, message: "bad") }
        var review = try review(model)
        review.run()
        await waitFor { review.failure == "bad" }
        #expect(review.phase == .asking && !model.isHalfApplied && driver.state.withLock { $0.ran.isEmpty })

        driver.state.withLock {
            $0.refusal = nil
            $0.failure = DatabaseError(kind: .query, message: "bad", resultsBefore: [QueryResult()])
        }
        review.run()
        await waitFor { review.phase == .halfApplied }
        #expect(model.isHalfApplied && model.text == mine && model.isEdited)
        var asked = 0
        model.confirm = { _, _ in asked += 1; return false }
        model.reload()
        #expect(asked == 1 && model.text == mine)

        // It is gone from the database, and is made from the text all the same.
        driver.state.withLock {
            $0.failure = nil
            $0.routines = [:]
            $0.next = ["a int": mine]
        }
        review = try self.review(model)
        review.run()
        await waitFor { model.notice != nil }
        #expect(!model.isHalfApplied && !model.isEdited && model.notice?.isWarning == false)
    }

    @Test(arguments: [true, false]) func aFailedSaveIsMarkedOnceTheSheetIsClosed(isAtomic: Bool) async throws {
        let driver = ServerDriver(isAtomic: isAtomic)
        let model = await loaded(driver)
        let text = "CREATE FUNCTION shop.sum(a int) retrun é;\n"
        model.text = text
        var review = try review(model)
        let error = DatabaseError(kind: .query, message: "bad", position: 33)
        let script = review.script
        driver.state.withLock {
            // Before anything is sent, it is one in the definition.
            if isAtomic { $0.failure = error } else { $0.refusal = error }
            if isAtomic { $0.failure?.position = script.position(33, inStatement: script.statements.count - 1) }
        }
        review.run()
        await waitFor { review.failure == "bad" }
        #expect(model.mark == nil)
        review.cancel()
        #expect(model.mark == .init(text: text, range: NSRange(location: 32, length: 6), message: "bad"))
        // Where something is missing at the end, the last there is.
        review = try self.review(model)
        #expect(model.mark == nil)
        driver.state.withLock {
            $0.failure?.position = script.position(42, inStatement: script.statements.count - 1)
            // The end of the definition as it is written.
            $0.refusal?.position = text.unicodeScalars.count + 1
        }
        review.run()
        await waitFor { review.failure == "bad" }
        review.cancel()
        #expect(model.mark?.range == NSRange(location: 39, length: 1))
        // An error that points nowhere marks nothing.
        review = try self.review(model)
        driver.state.withLock {
            $0.failure?.position = nil
            $0.refusal?.position = nil
        }
        review.run()
        await waitFor { review.failure == "bad" }
        review.cancel()
        #expect(model.mark == nil)
    }

    /// SQL Server gets a plain `CREATE` as `CREATE OR ALTER`, so it points further on than the text has it.
    @Test func theMarkIsRightWhereOtherWordsWereSent() async throws {
        var driver = ServerDriver()
        driver.dialect = .sqlServer
        driver.replaces = true
        let model = await loaded(driver)
        let text = "CREATE FUNCTION shop.sum(a int) retrun é;\n"
        model.text = text
        let review = try review(model)
        let sent = try #require(review.script.statements.last)
        #expect(sent == "CREATE OR ALTER FUNCTION shop.sum(a int) retrun é")
        let position = (sent as NSString).range(of: "retrun").location + 1
        let error = DatabaseError(
            kind: .query, message: "bad", position: review.script.position(position, inStatement: review.script.statements.count - 1))
        driver.state.withLock { $0.failure = error }
        review.run()
        await waitFor { review.failure == "bad" }
        review.cancel()
        #expect(model.mark == .init(text: text, range: (text as NSString).range(of: "retrun"), message: "bad"))
    }

    @Test func theMarkOfAFailedSaveShowsInTheEditorUntilTheTextChanges() async throws {
        let driver = ServerDriver(isAtomic: false)
        let pane = RoutinePane(place: Self.place, connections: store(driver), appearance: Appearance())
        let window = FieldWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 760), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        defer { window.close() }
        pane.viewDidAttach()
        await waitFor { editor(in: pane.view)?.string.hasSuffix("one") == true }
        let editor = try #require(editor(in: pane.view))
        editor.insertText(" retrun", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        let at = (editor.string as NSString).range(of: "retrun")
        driver.state.withLock { $0.refusal = DatabaseError(kind: .query, message: "bad", position: at.location + 1) }
        let review = try review(pane.model)
        review.run()
        await waitFor { review.failure == "bad" }
        #expect(editor.problems.shown.isEmpty)
        review.cancel()
        await waitFor { editor.problems.shown.map(\.range) == [at] }
        #expect(editor.problems.shown.first?.message == "bad")
        editor.insertText(";", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        #expect(editor.problems.shown.isEmpty)
    }

    @Test func aWindowKeepsOneTabForAFunction() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        let sum = Self.place.routine
        controller.connectionsModel.onEditRoutine("gone", "app", sum)
        controller.newTab(directory: nil)
        controller.connectionsModel.onEditRoutine("gone", "app", sum)
        #expect(controller.layout.tabs.count == 3)
        var other = sum
        other.signature = "a text"
        controller.connectionsModel.onEditRoutine("gone", "app", other)
        #expect(controller.layout.tabs.count == 4)
        let pane = try #require(controller.activePane as? RoutinePane)
        #expect(pane.title == "sum" && !pane.hasUnappliedEdits)
        #expect(controller.databasePanes(on: "gone", database: "app").count == 2)

        // The connection is gone: there is no driver to make anything with.
        controller.connectionsModel.onCreate("gone", "app", "shop", .function)
        #expect(controller.layout.tabs.count == 4)

        let saved = try #require(controller.snapshot(logging: false))
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(saved))
        #expect((copy.activePane as? RoutinePane)?.model.place == pane.model.place)
        #expect(RoutinePane(settings: ["connection": "s", "name": "t", "kind": "table"], connections: nil, appearance: Appearance()) == nil)
    }

    /// The text is there to type in as soon as it is read, and typing is an edit.
    @Test func theTextTakesTheKeyboard() async throws {
        let store = store(ServerDriver())
        let pane = RoutinePane(place: Self.place, connections: store, appearance: Appearance())
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 600, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.orderFrontRegardless()
        defer { window.close() }
        window.makeFirstResponder(pane.keyView)
        pane.viewDidAttach()
        await waitFor { window.firstResponder is CodeTextView }
        let editor = try #require(window.firstResponder as? CodeTextView)
        #expect(pane.keyView === editor && editor.string == "CREATE FUNCTION shop.sum(a int) one")
        editor.insertText("!", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        #expect(pane.model.text.hasSuffix("one!") && pane.title == "• sum")
    }

    /// One for a real driver, shown in a window as undo needs one.
    private func shown() -> (RoutinePane, FieldWindow) {
        let store = ConnectionStore(registry: DriverRegistry([PostgresDriver()]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "Local", driver: "postgres", values: [:]))
        kept.append(store)
        let place = RoutinePlace(
            connection: "s", database: "app", routine: CatalogObject(kind: .function, schema: "shop", name: ""))
        let pane = RoutinePane(place: place, connections: store, appearance: Appearance())
        let window = FieldWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 760), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.orderFrontRegardless()
        pane.viewDidAttach()
        return (pane, window)
    }

    private func editor(in view: NSView) -> CodeTextView? {
        (view as? CodeTextView) ?? view.subviews.lazy.compactMap { self.editor(in: $0) }.first
    }

    @Test func theFieldsAndTheTextFollowEachOther() async throws {
        let (pane, window) = shown()
        defer { window.close() }
        let model = pane.model
        await waitFor { editor(in: pane.view)?.string == model.text }
        let editor = try #require(editor(in: pane.view))
        editor.undoManager?.groupsByEvent = false
        func one(_ change: () -> Void) {
            editor.undoManager?.beginUndoGrouping()
            change()
            editor.undoManager?.endUndoGrouping()
        }
        one { model.addArgument() }
        one { model.edit { $0.name = "Total" } }
        #expect(editor.string.hasPrefix("CREATE FUNCTION shop.\"Total\"(arg1 integer)\n") && model.text == editor.string)
        #expect(pane.title == "• Total")
        let row = try #require(model.fields?.arguments.first?.id)

        // Typed in the text.
        let at = (editor.string as NSString).range(of: "arg1 integer")
        one { editor.insertText("OUT arg1 integer, b text", replacementRange: at) }
        #expect(model.fields?.arguments == [.init(mode: "OUT", name: "arg1", type: "integer"), .init(name: "b", type: "text")])
        #expect(model.fields?.arguments.first?.id == row)

        editor.undoManager?.undo()
        #expect(model.fields?.arguments == [.init(name: "arg1", type: "integer")])
        editor.undoManager?.undo()
        #expect(model.fields?.name == "new_function" && model.fields?.arguments.count == 1)

        // Half a statement: the fields keep what they had, and write nothing.
        model.text = "CREATE FUNC"
        #expect(!model.fieldsFollow && model.fields?.arguments.count == 1)
        model.edit { $0.name = "lost" }
        #expect(model.text == "CREATE FUNC")
        model.text = "CREATE PROCEDURE p(a int) AS $$ $$ LANGUAGE sql"
        #expect(model.fieldsFollow && model.kind == "procedure" && model.fields?.language == "sql")
    }

    @Test func aFieldKeepsWhatIsHalfTyped() async throws {
        let (pane, window) = shown()
        defer { window.close() }
        let model = pane.model
        model.addArgument()
        model.addArgument()
        // Without a type, `arg1` alone would read as one.
        model.edit { $0.arguments[0].type = "" }
        #expect(model.fields?.arguments[0] == .init(name: "arg1", type: ""))
        model.edit { $0.arguments[0].name = "" }
        model.edit { $0.arguments[0].type = "date" }
        model.edit { $0.arguments[0].name = "since" }
        #expect(model.text.contains("(since date, arg2 integer)"))
    }

    @Test func theOtherKindHasItsOwnTemplate() async throws {
        let (pane, window) = shown()
        defer { window.close() }
        let model = pane.model
        model.become(.procedure)
        #expect(model.text.hasPrefix("CREATE PROCEDURE shop.new_procedure()") && !model.isEdited && pane.title == "New procedure")
        model.become(.function)
        model.edit { $0.name = "kept" }
        model.addArgument()
        model.edit { $0.options = [1, 0, 1] }
        model.become(.procedure)
        #expect(model.text.hasPrefix("CREATE PROCEDURE shop.kept(arg1 integer)\nSECURITY DEFINER\nLANGUAGE plpgsql\nAS $$\nBEGIN\n    -- "))
        model.become(.function)
        #expect(model.fields?.returns == "integer" && model.text.contains("RETURN NULL;"))
    }
    @Test func aNewOneStartsAtItsName() async throws {
        let (pane, window) = shown()
        defer { window.close() }
        _ = window.makeFirstResponder(pane.keyView)
        await waitFor { window.fields == ["new_function"] }
    }

    /// On a slow machine the template is there before the fields are.
    @Test func itStartsAtItsNameWhenTheFieldsComeLate() async throws {
        let store = ConnectionStore(registry: DriverRegistry([PostgresDriver()]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "Local", driver: "postgres", values: [:]))
        let pane = RoutinePane(
            place: RoutinePlace(
                connection: "s", database: "app", routine: CatalogObject(kind: .function, schema: "shop", name: "")),
            connections: store, appearance: Appearance())
        pane.viewDidAttach()
        try await Task.sleep(for: .milliseconds(30))
        let window = FieldWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 760), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane.view
        _ = window.makeFirstResponder(pane.keyView)
        window.orderFrontRegardless()
        await waitFor { window.fields == ["new_function"] }
    }

    /// Or Save would run what is no longer shown.
    @Test func undoingIsAnEditToo() {
        let (scroll, editor) = (NSScrollView(), CodeTextView())
        editor.fill(scroll)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        var texts: [String] = []
        editor.onEdit = { [unowned editor] in texts.append(editor.string) }
        editor.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        editor.undoManager?.undo()
        editor.undoManager?.redo()
        #expect(texts == ["a", "", "a"])
    }

    @Test func theEditorCompletesFromWhatThePanelHasRead() async throws {
        let pane = newOne(ServerDriver())
        let (model, store) = (pane.model, try #require(kept.last))
        var asked: [String] = []
        model.names.onNeeded = { asked.append("\($0) \($1 ?? "-")") }
        #expect(model.assistance == EditorAssistance(Appearance()) && model.assistance.usesNames)
        #expect(model.names.known.catalog.isEmpty)
        // Only an edit has the database read, and only the first.
        #expect(asked.isEmpty)
        model.text += "-- a"
        model.text += "b"
        #expect(asked == ["s app"])
        store.connect("s")
        await waitFor { if case .connected = store.state("s") { true } else { false } }
        store.loadCatalog("s", database: "app")
        await waitFor { !model.names.known.catalog.isEmpty && model.names.known.schema != nil }
        // Where the body's own names are looked for, not where the function is.
        #expect(model.names.known.schema == "home" && model.names.known.catalog.map(\.name) == ["shop"])

        var off = Appearance()
        off.databaseCompletesObjects = false
        off.databaseHintsParameters = false
        pane.apply(off)
        #expect(!model.assistance.usesNames)
    }
}
