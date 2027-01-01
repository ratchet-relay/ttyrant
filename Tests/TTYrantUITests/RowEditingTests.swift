import AppKit
import DatabaseDriver
import Foundation
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// `id` is the key, numbered by the server; `total` is computed by the query.
private let people = EditableRows(
    table: CatalogObject(kind: .table, schema: "public", name: "people"),
    columns: [
        .init(name: "id", type: "integer", isNullable: false, isNumbered: true), .init(name: "name", type: "text"),
        .init(name: "code", type: "text", isNullable: false, readOnlyReason: "“code” is computed by the table"), nil,
    ], key: [0])

private let shown = QueryResult(
    columns: ["id", "name", "code", "total"].map { .init(name: $0, typeName: "text") },
    rows: [["1", "Ann", "a", "10"], ["2", nil, "b", "20"], ["3", "Cy", "c", "30"]])

@Suite struct RowEditsTests {
    @Test func everyKindOfChangeIsUndoneAndRedone() {
        var edits = RowEdits(shown, people)
        let steps: [(inout RowEdits) -> Void] = [
            { $0.set(.text("Bo"), row: 1, column: 1) }, { $0.set(.null, row: 1, column: 1) }, { $0.set(.text("Al"), row: 0, column: 1) },
            { $0.delete([1, 2]) }, { $0.keep([2]) }, { _ = $0.add() }, { $0.set(.text("x"), row: 3, column: 1) },
            { _ = $0.add() }, { $0.delete([3]) }, { $0.restore([0, 1]) },
        ]
        var states = [edits.changes.changes]
        var made: [Bool] = []
        for step in steps {
            made.append(edits.step(step))
            states.append(edits.changes.changes)
        }
        // NULL is what the row has: undone by hand, it is still a step.
        #expect(!made.contains(false))
        for state in states.dropLast().reversed() {
            #expect(edits.undo() != nil)
            #expect(edits.changes.changes == state)
        }
        #expect(edits.undo() == nil && edits.isEmpty)
        for state in states.dropFirst() {
            #expect(edits.redo() != nil)
            #expect(edits.changes.changes == state)
        }
        #expect(edits.redo() == nil)
    }

    @Test func undoGivesTheRowsAndANewChangeEndsRedo() {
        var edits = RowEdits(shown, people)
        #expect(edits.step { $0.delete([0, 2]) })
        #expect(edits.step { _ = $0.add() })
        #expect(edits.step { _ = $0.add() })
        #expect(edits.step { $0.set(.text("x"), row: 4, column: 1) })
        #expect(edits.step { $0.delete([3]) })
        #expect(edits.undo() == [3] && edits.undo() == [4] && edits.undo() == [] && edits.redo() == [4])
        #expect(edits.undo() == [] && edits.undo() == [] && edits.undo() == [0, 2])
        // Nothing changed: no step, and redo stays.
        #expect(!edits.step { $0.set(.null, row: 1, column: 1) } && edits.canRedo)
        #expect(edits.step { $0.set(.text("Bo"), row: 1, column: 1) } && !edits.canRedo)
        edits.lock = "locked"
        #expect(edits.undo() == nil && edits.count == 1)
    }

    @Test func changesBecomeWhatTheDriverWrites() {
        var edits = RowEdits(shown, people)
        edits.set(.text("Bo"), row: 1, column: 1)
        edits.delete([2])
        let new = edits.add()
        #expect(new == 3 && edits.rowCount == 4 && edits.count == 3)
        #expect(edits.value(row: 3, column: 1) == .standard)
        edits.set(.null, row: 3, column: 1)
        edits.set(.text("7"), row: 3, column: 0)
        edits.set(.standard, row: 3, column: 0)
        let (changes, rows) = edits.changes
        #expect(changes == [
            .update(row: shown.rows[1], values: [.init(1, "Bo")]), .delete(row: shown.rows[2]), .insert(values: [.init(1, nil)]),
        ])
        #expect(rows == [1, 2, 3])
    }

    @Test func aValuePutBackIsNoChange() {
        var edits = RowEdits(shown, people)
        edits.set(.text("Bo"), row: 0, column: 1)
        edits.set(.text("Ann"), row: 0, column: 1)
        #expect(edits.isEmpty)
        // NULL is not the empty string.
        edits.set(.text(""), row: 1, column: 1)
        #expect(edits.count == 1)
        edits.restore([1])
        #expect(edits.isEmpty)
        // To the database, an accent written in two ways is two texts.
        var accents = RowEdits(QueryResult(columns: shown.columns, rows: [["1", "\u{e9}", "a", "1"]]), people)
        accents.set(.text("e\u{301}"), row: 0, column: 1)
        #expect(accents.count == 1)
    }

    @Test func whatCannotBeChangedSaysWhy() {
        var edits = RowEdits(shown, people)
        #expect(edits.refusal(row: 0, column: 1) == nil)
        #expect(edits.refusal(row: 0, column: 2) == "“code” is computed by the table")
        #expect(edits.refusal(row: 0, column: 3) == "the query computes this column")
        edits.set(.text("x"), row: 0, column: 2)
        edits.set(.text("x"), row: 0, column: 3)
        #expect(edits.isEmpty)
        edits.delete([0])
        #expect(edits.refusal(row: 0, column: 1) == "the row is to be deleted")

        var table = people
        table.missingFromNewRows = ["email"]
        var narrow = RowEdits(shown, table)
        #expect(narrow.refusalToAdd == "Add “email” to the query to add rows")
        #expect(narrow.add() == nil && narrow.isEmpty)
    }

    @Test func aLockedOneTakesNothing() {
        var edits = RowEdits(shown, people)
        edits.delete([0])
        edits.lock = "why"
        edits.set(.text("x"), row: 1, column: 1)
        edits.delete([1])
        #expect(edits.add() == nil && edits.count == 1 && edits.refusal(row: 1, column: 1) == "why")
    }

    @Test func aRowThatIsKeptAfterAllHasItsChanges() {
        var edits = RowEdits(shown, people)
        edits.set(.text("Bo"), row: 1, column: 1)
        edits.delete([1])
        #expect(edits.count == 1 && edits.changes.changes == [.delete(row: shown.rows[1])])
        #expect(edits.value(row: 1, column: 1) == .null)
        edits.keep([1])
        #expect(edits.changes.changes == [.update(row: shown.rows[1], values: [.init(1, "Bo")])])
        edits.delete([1])
        edits.restore([1])
        #expect(edits.isEmpty)
    }

    @Test func newRowsGoWithoutATrace() {
        var edits = RowEdits(shown, people)
        for name in ["x", "y", "z"] {
            guard let row = edits.add() else { continue }
            edits.set(.text(name), row: row, column: 1)
        }
        edits.delete([0, 3, 5])
        #expect(edits.rowCount == 4 && edits.value(row: 3, column: 1) == .text("y"))
        #expect(edits.changes.changes == [.delete(row: shown.rows[0]), .insert(values: [.init(1, "y")])])
    }

    @Test func savedRowsAreFoundByTheirKeys() {
        let found = RowEdits(shown, people).find([["3"], ["9"], ["1"]])
        #expect(found.rows == [0, 2] && found.missing == 1)
    }
}

/// A server with the table `people`. `select` reads it, and saving writes to it.
private struct RowServer: DatabaseDriver {
    struct State {
        var rows = shown.rows
        var runs: [String] = []
        var saves: [[RowChange]] = []
        var isInTransaction = false
        var editability = RowEditability.editable(people)
        var failure: RowSaveError?
        /// Holds a save until it is canceled.
        var holds = false
        var holdsRun = false
        var holdsAnswer = false
        /// Holds what a tab asks once the results of a run are shown.
        var holdsEnd = false
        var asked = 0
        var asksLate = false
        var runAgainFailure: DatabaseError?
        /// Whether that failure ends the transaction too.
        var endsTransaction = false
        var connects = 0
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let id = "rows"
    let name = "Rows"
    let dialect = SQLDialect(keywords: ["select", "from"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    var capabilities: DriverCapabilities { .init(editabilityClearsWarnings: state.withLock { $0.asksLate }) }

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        state.withLock { $0.connects += 1 }
        return Connection(database: settings["db"] ?? "app", server: self)
    }

    actor Connection: DatabaseConnection {
        nonisolated let summary = "Rows"
        nonisolated let database: String?
        let server: RowServer

        init(database: String, server: RowServer) {
            self.database = database
            self.server = server
        }

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            while server.state.withLock({ $0.holdsRun }) { try? await Task.sleep(for: .milliseconds(2)) }
            let rows = server.state.withLock {
                $0.runs.append(sql)
                return $0.rows
            }
            return sql.split(separator: ";").map { statement in
                guard statement.contains("select") else { return QueryResult(status: "OK") }
                var result = QueryResult(columns: shown.columns, rows: rows)
                result.source = .init(sql: String(statement), columns: [])
                return result
            }
        }
        func runAgain(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            let failure = server.state.withLock { state in
                if state.runAgainFailure != nil, state.endsTransaction { state.isInTransaction = false }
                return state.runAgainFailure
            }
            if let failure { throw failure }
            return try await run(sql, rowLimit: rowLimit)
        }
        func setSchema(_ name: String) async throws {}
        func editability(of result: QueryResult) async throws -> RowEditability {
            server.state.withLock { $0.asked += 1 }
            while server.state.withLock({ $0.holdsAnswer }) { try? await Task.sleep(for: .milliseconds(2)) }
            return server.state.withLock { $0.editability }
        }
        func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript {
            let syntax = RowSyntax(
                name: { $0 }, rowOfDefaults: "DEFAULT VALUES", returnsRows: false, lock: { "\($0) \($1) \($2)" },
                literal: { text, _, _ in
                    if text == "bad" { throw RowSyntax.BadValue("not that.") }
                    return "'\(text)'"
                })
            return try syntax.script(for: changes, in: rows, session: [])
        }
        func save(_ script: RowScript) async throws -> SavedRows {
            while server.state.withLock({ $0.holds }) {
                if Task.isCancelled { throw RowSaveError(DatabaseError(kind: .canceled, message: "stopped")) }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return try server.state.withLock { state in
                if let failure = state.failure { throw failure }
                state.saves.append(script.changes)
                return SavedRows(keys: script.changes.map { change in
                    switch change {
                    case .update(let row, let values):
                        guard let place = state.rows.firstIndex(where: { $0[0] == row[0] }) else { return nil }
                        for value in values { state.rows[place][value.column] = value.text }
                        return [state.rows[place][0]]
                    case .delete(let row):
                        state.rows.removeAll { $0[0] == row[0] }
                        return nil
                    case .insert(let values):
                        var row: [String?] = ["\(state.rows.count + 10)", nil, "n", "0"]
                        for value in values { row[value.column] = value.text }
                        state.rows.insert(row, at: 0)
                        return [row[0]]
                    }
                })
            }
        }
        nonisolated func cancel() {}
        func isInTransaction() async -> Bool {
            while server.state.withLock({ $0.holdsEnd }) { try? await Task.sleep(for: .milliseconds(2)) }
            return server.state.withLock { $0.isInTransaction }
        }
        func databases() async throws -> [String] { ["app", "other"] }
        func currentSchema() async -> String? { nil }
        func catalog() async throws -> [CatalogNode] { [] }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

@MainActor
@Suite struct RowEditingTests {
    @MainActor private final class Asked {
        var questions: [String] = []
        var details: [String] = []
        var answer = true
    }

    private let server = RowServer()
    private let store: ConnectionStore
    private let pane: QueryPane
    private let window: NSWindow
    private let asked = Asked()

    init() {
        store = ConnectionStore(registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "rows", values: ["db": "app"]))
        pane = QueryPane(settings: ["connection": "s"], appearance: Appearance(), connections: store)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.layoutIfNeeded()
        pane.confirm = { [asked] question, detail, _ in
            asked.questions.append(question)
            asked.details.append(detail)
            return asked.answer
        }
    }

    private func finish() {
        window.attachedSheet.map(window.endSheet)
        window.close()
        pane.terminate()
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: location)
    }

    private func run(_ sql: String = "select * from people") async {
        (pane.keyView as? NSTextView)?.string = sql
        pane.runAll()
        await wait { !pane.isBusy }
    }

    /// Changes a name, and opens the review of it.
    private func review(_ name: String = "Bo") async -> RowSaveReview? {
        pane.grid.setValue(.text(name), row: 1, column: 1)
        pane.reviewRows()
        await wait { !pane.isBusy }
        return pane.rowReview
    }

    private var table: ResultTableView? { pane.grid.scrollView.documentView as? ResultTableView }
    private var field: NSTextField? { table?.subviews.compactMap { $0 as? NSTextField }.first }

    private func type(_ text: String) {
        guard let editor = field?.currentEditor() as? NSTextView else {
            Issue.record("Nothing is being typed.")
            return
        }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    private func press(_ command: Selector) { field?.currentEditor()?.doCommand(by: command) }

    @Test func aChangeIsReviewedSavedAndReadAgain() async throws {
        await run()
        #expect(pane.grid.edits != nil && pane.rowNote.stringValue.isEmpty)
        pane.grid.select([2])
        pane.grid.deleteRows()
        let review = try #require(await review())
        #expect(pane.rowNote.stringValue == "2 unsaved rows")
        #expect(review.script.statements.map(\.sql) == [
            "DELETE FROM public.people WHERE id = '3'", "UPDATE public.people SET name = 'Bo' WHERE id = '2'",
        ])
        #expect(server.state.withLock { $0.saves.isEmpty })
        review.save()
        await wait { pane.footer.stringValue.hasPrefix("Saved 2 rows") && !pane.isBusy }
        #expect(server.state.withLock { $0.rows } == [["1", "Ann", "a", "10"], ["2", "Bo", "b", "20"]])
        #expect(server.state.withLock { $0.runs.count } == 2)
        #expect(pane.grid.edits?.isEmpty == true && pane.grid.selectedRows == [1] && pane.rowReview == nil)
        #expect(!pane.isReviewingRows && pane.tablesWithUnsavedRows.isEmpty)
        finish()
    }

    @Test func aNewRowIsFoundByTheKeyItGot() async throws {
        await run()
        pane.grid.addRow()
        // The keyboard is in the first column the server does not number.
        type("New")
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(pane.grid.edits?.changes.changes == [.insert(values: [.init(1, "New")])])
        pane.reviewRows()
        await wait { pane.rowReview != nil }
        pane.rowReview?.save()
        await wait { pane.footer.stringValue.hasPrefix("Saved 1 row") && !pane.isBusy }
        #expect(pane.grid.selectedRows == [0])
        finish()
    }

    @Test func keysTypeMoveAndCallOff() async throws {
        await run()
        pane.grid.edit(row: 0, column: 0)
        type("5")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(pane.grid.edits?.value(row: 0, column: 0) == .text("5"))
        // On past what cannot be changed, to the next row.
        type("Al")
        press(#selector(NSResponder.insertTab(_:)))
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("Al") && field?.stringValue == "2")
        type("6")
        press(#selector(NSResponder.cancelOperation(_:)))
        #expect(field == nil && pane.grid.edits?.count == 1)

        // Left empty, NULL stays NULL.
        pane.grid.edit(row: 1, column: 1)
        #expect(field?.placeholderString == "NULL")
        type("x")
        type("")
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(pane.grid.edits?.count == 1)
        pane.grid.setValue(.text(""), row: 1, column: 1)
        #expect(pane.grid.edits?.count == 2)

        pane.grid.edit(row: 0, column: 3)
        #expect(field == nil && pane.footer.stringValue == "Read-only: the query computes this column")
        finish()
    }

    @Test(arguments: [true, false]) func aValueOfSeveralLinesIsTypedInAPopover(keeps: Bool) async throws {
        server.state.withLock { $0.rows[0][1] = "one\ntwo" }
        await run()
        pane.grid.edit(row: 0, column: 1)
        #expect(field == nil)
        let popover = try #require(pane.grid.popover)
        let view = try #require(popover.contentViewController?.view.descendants(NSTextView.self).first)
        #expect(view.isEditable && view.string == "one\ntwo" && !view.isAutomaticQuoteSubstitutionEnabled)
        view.insertText("\n\"three\"", replacementRange: NSRange(location: 7, length: 0))
        if keeps {
            // A popover of a window that is not on screen does not say so itself.
            pane.grid.popoverWillClose(Notification(name: NSPopover.willCloseNotification, object: popover))
        } else { view.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text(keeps ? "one\ntwo\n\"three\"" : "one\ntwo"))
        #expect(pane.grid.edits?.isEmpty == !keeps)
        finish()
    }

    // MARK: Undo

    /// As the Edit menu asks: from whoever has the keyboard, up the chain of
    /// responders, where the window has a history too.
    private func menu(_ action: String, from responder: NSResponder? = nil) {
        nextEvent()
        _ = (responder ?? window.firstResponder)?.tryToPerform(Selector((action)), with: nil)
        nextEvent()
    }

    /// What is typed in one event is undone in one.
    private func nextEvent() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

    @Test func undoAfterACellWasLeftTakesBackItsChange() async throws {
        await run()
        weak var gone: NSTextView?
        autoreleasepool {
            pane.grid.edit(row: 0, column: 1)
            type("Al")
            nextEvent()
            gone = field?.currentEditor() as? NSTextView
            press(#selector(NSResponder.insertNewline(_:)))
        }
        await wait { gone == nil }
        #expect(window.undoManager?.canUndo == false)
        // The window's own calls no editor that is gone.
        window.undoManager?.undo()
        #expect(window.firstResponder === table && pane.grid.edits?.value(row: 0, column: 1) == .text("Al"))
        menu("undo:")
        #expect(pane.grid.edits?.isEmpty == true && !pane.savesRows && pane.grid.selectedRows == [0])
        menu("undo:")
        menu("redo:")
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("Al") && pane.savesRows)
        finish()
    }

    @Test func undoInACellIsOfTheTypingFirst() async throws {
        await run()
        pane.grid.edit(row: 0, column: 1)
        type("Al")
        menu("undo:")
        #expect(field?.stringValue == "Ann")
        menu("redo:")
        #expect(field?.stringValue == "Al")
        menu("undo:")
        // What was undone is not kept.
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(pane.grid.edits?.isEmpty == true)

        pane.grid.edit(row: 0, column: 1)
        type("Al")
        press(#selector(NSResponder.insertTab(_:)))
        // In the next cell, with nothing typed in it.
        #expect(field?.stringValue == "2")
        menu("undo:")
        #expect(field == nil && pane.grid.edits?.isEmpty == true && window.firstResponder === table)
        pane.grid.edit(row: 1, column: 0)
        menu("redo:")
        #expect(field == nil && pane.grid.edits?.value(row: 0, column: 1) == .text("Al"))
        menu("undo:")
        // Typing is not lost to a redo of something else.
        pane.grid.edit(row: 1, column: 0)
        type("7")
        menu("redo:")
        #expect(field?.stringValue == "7")
        finish()
    }

    @Test func undoInThePopoverIsOfTheTypingFirst() async throws {
        server.state.withLock { $0.rows[0][1] = "one\ntwo" }
        await run()
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        weak var gone: NSTextView?
        func open() throws -> NSTextView {
            pane.grid.edit(row: 0, column: 1)
            return try #require(pane.grid.popover?.contentViewController?.view.descendants(NSTextView.self).first)
        }
        var view: NSTextView? = try open()
        view?.insertText("\nthree", replacementRange: NSRange(location: 7, length: 0))
        menu("undo:", from: view)
        #expect(view?.string == "one\ntwo")
        menu("redo:", from: view)
        #expect(view?.string == "one\ntwo\nthree")
        #expect(view?.window?.undoManager?.canUndo != true && window.undoManager?.canUndo == false)
        gone = view
        view = nil
        pane.grid.commitTyping()
        window.undoManager?.undo()
        #expect(gone?.undoManager !== window.undoManager)
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("one\ntwo\nthree"))
        pane.grid.undo()
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("one\ntwo") && pane.grid.edits?.count == 1)
        menu("undo:", from: try open())
        #expect(pane.grid.edits?.isEmpty == true)
        finish()
    }

    /// Text of several lines goes on from the cell to the popover.
    @Test func undoAfterLinesWereAddedInACellTakesBackOnlyThem() async throws {
        await run()
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        pane.grid.undo()
        pane.grid.edit(row: 0, column: 1)
        type("def")
        nextEvent()
        press(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        let view = try #require(pane.grid.popover?.contentViewController?.view.descendants(NSTextView.self).first)
        #expect(field == nil && view.string == "def\n" && view.selectedRange() == NSRange(location: 4, length: 0))
        // Neither ends the typing, nor what there is to redo in the grid.
        menu("redo:", from: view)
        #expect(view.string == "def\n" && pane.grid.edits?.canRedo == true && pane.grid.edits?.isEmpty == true)
        view.insertText("x", replacementRange: view.selectedRange())
        menu("undo:", from: view)
        #expect(view.string == "def\n")
        menu("undo:", from: view)
        #expect(view.string == "def" && pane.grid.edits?.isEmpty == true)
        menu("redo:", from: view)
        #expect(view.string == "def\n")
        menu("undo:", from: view)
        // What was typed in the cell is the step before it.
        menu("undo:", from: view)
        #expect(pane.grid.edits?.isEmpty == true)
        pane.grid.redo()
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("def"))
        finish()
    }

    @Test func undoTakesBackThatRowsAreToBeDeleted() async throws {
        await run()
        window.makeFirstResponder(table)
        pane.grid.setValue(.text("Al"), row: 0, column: 1)
        pane.grid.select([0, 2])
        pane.grid.deleteRows()
        #expect(pane.grid.edits?.state(of: 0) == .deleted && pane.grid.edits?.state(of: 2) == .deleted)
        pane.grid.select([1])
        menu("undo:")
        // The row changed before is still changed.
        #expect(pane.grid.edits?.state(of: 0) == .changed && pane.grid.edits?.state(of: 2) == .same)
        #expect(pane.grid.selectedRows == [0, 2] && pane.rowNote.stringValue == "1 unsaved row")
        menu("redo:")
        #expect(pane.grid.edits?.state(of: 0) == .deleted && pane.grid.edits?.state(of: 2) == .deleted)
        #expect(pane.rowNote.stringValue == "2 unsaved rows")
        finish()
    }

    @Test func undoInTheQueryStillWorksAfterACellWasEdited() async throws {
        await run("")
        let query = try #require(pane.keyView as? NSTextView)
        window.makeFirstResponder(query)
        query.insertText("select * from people", replacementRange: query.selectedRange())
        nextEvent()
        pane.runAll()
        await wait { !pane.isBusy && pane.grid.edits != nil }
        pane.grid.edit(row: 0, column: 1)
        type("Al")
        press(#selector(NSResponder.insertNewline(_:)))
        window.makeFirstResponder(query)
        menu("undo:")
        #expect(query.string.isEmpty && pane.grid.edits?.count == 1)
        menu("redo:")
        #expect(query.string == "select * from people" && pane.grid.edits?.count == 1)
        finish()
    }

    /// What is typed in a cell is a change too, before the typing ends.
    @Test func aViewDoesNotRunWhereACellIsBeingTypedIn() async throws {
        let view = QueryPane(settings: ["connection": "s"], appearance: Appearance(), connections: store)
        defer { view.terminate() }
        pane.run("select * from people", of: view, explains: false)
        await wait { !pane.isBusy && pane.grid.edits != nil }
        #expect(pane.canRunAgain(for: view))
        pane.grid.edit(row: 0, column: 1)
        type("Al")
        #expect(!pane.canRunAgain(for: view) && pane.grid.edits?.count == 1)
        finish()
    }

    @Test func nothingIsUndoneUnderTheReview() async throws {
        await run()
        let review = try #require(await review())
        pane.grid.undo()
        #expect(pane.grid.edits?.count == 1)
        review.save()
        await wait { pane.footer.stringValue.hasPrefix("Saved 1 row") && !pane.isBusy }
        // Saved, it is no longer there to undo.
        pane.grid.undo()
        #expect(pane.grid.edits?.isEmpty == true && pane.grid.edits?.canUndo == false)
        finish()
    }

    @Test func commandDeleteMarksRowsAndTakesItBack() async throws {
        await run()
        let table = try #require(table)
        window.makeFirstResponder(table)
        pane.grid.select([0, 1])
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
        #expect(table.performKeyEquivalent(with: key))
        #expect(pane.grid.edits?.count == 2 && pane.savesRows)
        #expect(table.performKeyEquivalent(with: key))
        #expect(pane.grid.edits?.isEmpty == true && !pane.savesRows)
        finish()
    }

    /// They come and go in a bar whose own size stays as it is.
    @Test func theButtonsCanBeClickedOnceTheRowsCanBeChanged() async throws {
        window.layoutIfNeeded()
        await run()
        window.layoutIfNeeded()
        let buttons = pane.view.descendants(ToolbarButton.self).filter { !$0.isHiddenOrHasHiddenAncestor }
        #expect(buttons.count == 5)
        #expect(buttons.allSatisfy { $0.frame.width > 10 && $0.frame.height > 10 })
        #expect(Set(buttons.map { $0.frame.minX }).count == 5)
        #expect(buttons.filter { $0.isEnabled }.count == 2)
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        pane.grid.select([1])
        #expect(buttons.allSatisfy { $0.isEnabled })
        finish()
    }

    @Test func readOnlyRowsSayWhy() async {
        server.state.withLock { $0.editability = .readOnly("the query joins tables") }
        await run()
        #expect(pane.grid.edits == nil && pane.rowNote.stringValue == "Read-only: the query joins tables" && !pane.rowNote.isHidden)
        pane.grid.setValue(.text("x"), row: 0, column: 1)
        #expect(pane.tablesWithUnsavedRows.isEmpty)
        finish()
    }

    @Test func aFailedSaveKeepsTheChangesAndShowsTheRow() async throws {
        server.state.withLock { $0.isInTransaction = true }
        await run()
        #expect(pane.status.isInTransaction)
        server.state.withLock {
            $0.failure = RowSaveError(change: 0, DatabaseError(kind: .query, message: "no"))
            $0.failure?.endedTransaction = true
        }
        let review = try #require(await review())
        #expect(review.note.hasPrefix("The tab has a transaction open."))
        review.save()
        await wait { review.failure != nil }
        // The next save is for good.
        #expect(!review.isInTransaction && !review.note.contains("transaction open"))
        #expect(review.failure == "no\nThe transaction you had open was rolled back, with everything done in it.")
        #expect(review.failed == 0 && review.phase == .asking && pane.grid.selectedRows == [1])
        #expect(pane.grid.edits?.count == 1 && !pane.status.isInTransaction)
        server.state.withLock {
            $0.failure = nil
            $0.isInTransaction = false
        }
        review.save()
        await wait { pane.footer.stringValue.hasPrefix("Saved 1 row") }
        await wait { !pane.isBusy }
        finish()
    }

    /// Saved twice, a new row would be there twice.
    @Test func whatMayBeSavedIsNotSavedAgain() async throws {
        await run()
        server.state.withLock {
            $0.failure = RowSaveError(DatabaseError(kind: .connection, message: "gone"))
            $0.failure?.mayBeSaved = true
        }
        let review = try #require(await review())
        review.save()
        await wait { review.phase == .uncertain }
        review.cancel()
        server.state.withLock { $0.failure = nil }
        #expect(pane.grid.edits?.lock != nil && pane.rowNote.stringValue.hasPrefix("Read-only: these changes may be saved already"))
        pane.reviewRows()
        #expect(!pane.isBusy && pane.rowReview == nil && server.state.withLock { $0.saves.isEmpty })
        // What was typed is there to copy until the user lets it go.
        #expect(pane.tablesWithUnsavedRows == ["people"] && pane.tablesMaybeSaved == ["people"])
        // No question about them says that they were not saved.
        asked.answer = false
        pane.runAll()
        pane.discardRows()
        var prompts = QueryPrompts()
        // Never the real question, which would wait for a click.
        prompts.closing = { _, _ in .cancel }
        prompts.discardRows = { [asked] in asked.details.append($1); return false }
        #expect(!pane.offerToSave(prompts))
        #expect(asked.details.count == 3 && asked.details.allSatisfy { $0.hasPrefix("They may be saved already") })
        finish()
    }

    @Test(arguments: [true, false]) func rowsSavedAndNotReadAgainAreSaidToBeWhereTheyAre(ends: Bool) async throws {
        server.state.withLock { $0.isInTransaction = true }
        await run()
        server.state.withLock {
            $0.runAgainFailure = DatabaseError(kind: .query, message: "too slow")
            $0.endsTransaction = ends
        }
        try #require(await review()).save()
        await wait { pane.footer.stringValue.contains("too slow") && !pane.isBusy }
        #expect(
            pane.footer.stringValue.hasPrefix(
                ends
                    ? "The open transaction was rolled back, with the rows just saved in it: "
                    : "Saved 1 row in the open transaction, but they could not be read again: "))
        #expect(pane.status.isInTransaction == !ends)
        finish()
    }

    @Test func aSaveCanBeStopped() async throws {
        await run()
        server.state.withLock { $0.holds = true }
        let review = try #require(await review())
        review.save()
        await wait { pane.isBusy }
        review.cancel()
        await wait { pane.rowReview == nil && !pane.isBusy }
        #expect(pane.footer.stringValue == "Canceled. Nothing was saved." && pane.grid.edits?.count == 1)
        #expect(server.state.withLock { $0.saves.isEmpty })
        finish()
    }

    @Test func aValueTheDatabaseWouldMisreadIsNotReviewed() async {
        await run()
        let review = await review("bad")
        #expect(review == nil && pane.footer.stringValue == "name: not that." && pane.grid.selectedRows == [1])
        #expect(pane.grid.edits?.count == 1)
        finish()
    }

    @Test func anOpenTransactionIsSaid() async throws {
        server.state.withLock { $0.isInTransaction = true }
        await run()
        let review = try #require(await review())
        #expect(review.note.hasPrefix("The tab has a transaction open."))
        review.save()
        await wait { pane.footer.stringValue.hasPrefix("Saved 1 row in the open transaction") && !pane.isBusy }
        finish()
    }

    /// The results are there before the run is over, and so is the menu of them.
    @Test func aResultPickedAsARunEndsIsAskedAboutToo() async throws {
        server.state.withLock { $0.holdsEnd = true }
        (pane.keyView as? NSTextView)?.string = "select 1 from people;select 2 from people"
        pane.runAll()
        await wait { pane.grid.edits != nil }
        #expect(pane.isBusy)
        try pick(0)
        #expect(pane.grid.edits == nil)
        server.state.withLock { $0.holdsEnd = false }
        await wait { !pane.isBusy }
        #expect(pane.grid.edits != nil && server.state.withLock { $0.asked } == 2)
        finish()
    }

    @Test func aResultPickedWhileNothingIsFoundToRunIsAskedAboutToo() async throws {
        let editor = try #require(pane.keyView as? NSTextView)
        for stops in [false, true] {
            await run("select 1 from people;select 2 from people")
            editor.string = stops ? "select 1" : " "
            pane.run()
            try pick(0)
            #expect(pane.grid.edits == nil)
            if stops { pane.cancel() }
            await wait { !pane.isBusy }
            #expect(pane.grid.edits != nil)
        }
        #expect(server.state.withLock { $0.runs.count } == 2)
        finish()
    }

    @Test func unsavedRowsAreAskedAboutBeforeTheyGo() async {
        await run()
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        asked.answer = false
        pane.runAll()
        #expect(!pane.isBusy && pane.grid.edits?.count == 1)
        pane.choose(database: "other")
        await wait { !pane.isBusy }
        #expect(pane.grid.edits?.count == 1 && pane.connectedDatabase == "app")
        pane.choose(schema: "tenant_b")
        await wait { !pane.isBusy }
        #expect(pane.grid.edits?.count == 1)
        pane.discardRows()
        #expect(pane.grid.edits?.count == 1)
        #expect(asked.questions == Array(repeating: "Discard the changes to a row of “people”?", count: 4))
        #expect(asked.details == Array(repeating: "They were not saved to the database.", count: 4))

        var prompts = QueryPrompts()
        // Never the real question, which would wait for a click.
        prompts.closing = { _, _ in .cancel }
        var closing: [String] = []
        prompts.discardRows = { closing = [$0, $1]; return false }
        #expect(!pane.offerToSave(prompts))
        #expect(closing == ["Discard the changes to a row of “people”?", "They were not saved to the database."])

        asked.answer = true
        pane.choose(database: "other")
        await wait { !pane.isBusy }
        // These rows are of the other database.
        #expect(pane.grid.edits == nil && pane.rowNote.stringValue == "Read-only: run the query again to edit these rows")
        finish()
    }

    @Test func theAppGoesOnWhileATabThatMovesAsksAboutItsRows() async {
        await run()
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        store.save(SavedConnection(id: "t", name: "T", driver: "rows", values: ["db": "app"]))
        var answered = 0
        var goesOn = false
        pane.confirm = { _, _, _ in
            goesOn = mainQueueGoesOn()
            // Only now: this test goes on inside the line above, and would try again before it has the answer.
            answered += 1
            return false
        }
        let moves: [@MainActor (QueryPane) -> Void] = [
            { $0.choose(connection: "t") }, { $0.choose(database: "other") }, { $0.choose(schema: "tenant_b") },
        ]
        for move in moves {
            goesOn = false
            for _ in 0..<20 where !goesOn {
                let before = answered
                // As a click does, and not from this test's task, which has the main queue.
                RunLoop.main.perform { [pane] in MainActor.assumeIsolated { move(pane) } }
                await wait { answered > before && !pane.isBusy }
            }
            #expect(goesOn)
        }
        #expect(pane.grid.edits?.count == 1 && pane.savedConnectionID == "s" && pane.connectedDatabase == "app")
        #expect(pane.connectionPicker.titleOfSelectedItem == "S" && pane.databasePicker.titleOfSelectedItem == "app")
        finish()
    }

    /// As after a script that changed where names are looked for.
    @Test func theRowsOfAnotherTableDoNotTakeThePlaceOfThoseSaved() async throws {
        await run()
        let review = try #require(await review())
        server.state.withLock {
            var other = people
            other.table = CatalogObject(kind: .table, schema: "tenant_b", name: "people")
            $0.editability = .editable(other)
            $0.rows = [["2", "theirs", "b", "20"]]
        }
        review.save()
        await wait { pane.footer.stringValue.hasPrefix("Saved 1 row") && !pane.isBusy }
        #expect(pane.footer.stringValue.contains("the query now reads another table"))
        #expect(pane.grid.result?.rows.count == 3 && pane.grid.edits == nil)
        #expect(pane.rowNote.stringValue == "Read-only: run the query again to edit these rows")
        finish()
    }

    /// Without its schema, the query is of another table there.
    @Test func anotherSchemaLetsGoOfTheRows() async {
        await run()
        pane.choose(schema: "tenant_b")
        await wait { !pane.isBusy }
        #expect(asked.questions.isEmpty && pane.grid.edits == nil)
        #expect(pane.rowNote.stringValue == "Read-only: run the query again to edit these rows")
        finish()
    }

    /// The question would take the warnings the user may ask for next.
    @Test func aServerThatForgetsWarningsIsAskedAtTheFirstChange() async throws {
        server.state.withLock { $0.asksLate = true }
        await run("select x from people join other")
        #expect(pane.rowNote.stringValue == "Read-only: the query joins tables")
        await run()
        #expect(server.state.withLock { $0.asked } == 0 && pane.grid.edits == nil && pane.rowNote.stringValue.isEmpty)
        pane.grid.open(row: 0, column: 1)
        await wait { !pane.isBusy }
        // And goes on with what was asked for.
        type("Al")
        press(#selector(NSResponder.insertNewline(_:)))
        #expect(server.state.withLock { $0.asked } == 1 && pane.grid.edits?.value(row: 0, column: 1) == .text("Al"))

        pane.discardRows()
        await run()
        server.state.withLock { $0.editability = .readOnly("it has no key") }
        pane.grid.select([1])
        pane.grid.deleteRows()
        await wait { !pane.isBusy }
        #expect(pane.grid.edits == nil && pane.rowNote.stringValue == "Read-only: it has no key")
        finish()
    }

    /// Two results that are the same, one of them known to be read-only.
    @Test func anAnswerThereIsIsNotAskedForAgain() async throws {
        server.state.withLock { $0.asksLate = true; $0.editability = .readOnly("it has no key") }
        await run("select * from people; select * from people")
        for index in [1, 0, 1] {
            try pick(index)
            await wait { !pane.isBusy }
            pane.grid.open(row: 0, column: 1)
            await wait { !pane.isBusy }
            #expect(pane.grid.askFirst == nil && pane.rowNote.stringValue == "Read-only: it has no key")
        }
        #expect(server.state.withLock { $0.asked } == 2)
        finish()
    }

    /// A field would put spaces in place of the line breaks.
    @Test func linesPastedInACellGoOnInAPopover() async throws {
        await run()
        pane.grid.edit(row: 1, column: 1)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("line one\nline two", forType: .string)
        let editor = try #require(field?.currentEditor() as? NSTextView)
        #expect(!editor.smartInsertDeleteEnabled)
        #expect(editor.readSelection(from: board, type: .string))
        #expect(field == nil)
        let popover = try #require(pane.grid.popover)
        let view = try #require(popover.contentViewController?.view.descendants(NSTextView.self).first)
        #expect(view.string == "line one\nline two" && !view.smartInsertDeleteEnabled)
        pane.grid.popoverWillClose(Notification(name: NSPopover.willCloseNotification, object: popover))
        #expect(pane.grid.edits?.value(row: 1, column: 1) == .text("line one\nline two"))
        finish()
    }

    /// Rows are made at the next layout, and would lie on top of the field.
    @Test func whatIsTypedIsNotCovered() async throws {
        await run()
        let table = try #require(table)
        pane.grid.addRow()
        window.layoutIfNeeded()
        table.layoutSubtreeIfNeeded()
        #expect(table.rowView(atRow: 3, makeIfNecessary: true) != nil && table.subviews.last === field)
        type("New")
        press(#selector(NSResponder.insertNewline(_:)))
        pane.grid.edit(row: 0, column: 0)
        type("5")
        press(#selector(NSResponder.insertTab(_:)))
        window.layoutIfNeeded()
        table.layoutSubtreeIfNeeded()
        #expect(field != nil && table.subviews.last === field)
        finish()
    }

    private func pick(_ index: Int) throws {
        let picker = try #require(pane.view.descendants(NSPopUpButton.self).first { $0.itemTitles.first?.hasPrefix("1. ") == true })
        picker.selectItem(at: index)
        picker.sendAction(picker.action, to: picker.target)
    }

    /// Another result picked while the server is asked about the first.
    @Test func anAnswerGoesToTheResultItIsAbout() async throws {
        server.state.withLock { $0.holdsAnswer = true }
        (pane.keyView as? NSTextView)?.string = "select 1; select 2"
        pane.runAll()
        await wait { server.state.withLock { $0.asked } == 1 }
        try pick(0)
        server.state.withLock { $0.holdsAnswer = false }
        await wait { !pane.isBusy }
        #expect(server.state.withLock { $0.asked } == 2 && pane.grid.edits != nil)
        try pick(1)
        #expect(!pane.isBusy && pane.grid.edits != nil)
        finish()
    }

    /// What was changed then would go when the rows come.
    @Test func nothingIsChangedWhileAQueryRuns() async {
        await run()
        server.state.withLock { $0.holdsRun = true }
        pane.runAll()
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        pane.grid.addRow()
        pane.grid.edit(row: 0, column: 1)
        #expect(field == nil && pane.grid.edits?.isEmpty == true)
        // A double click still shows the whole value.
        pane.grid.open(row: 0, column: 1)
        let view = pane.grid.popover?.contentViewController?.view.descendants(NSTextView.self).first
        #expect(view?.string == "Ann" && view?.isEditable == false)
        server.state.withLock { $0.holdsRun = false }
        await wait { !pane.isBusy }
        pane.grid.setValue(.text("Bo"), row: 1, column: 1)
        #expect(pane.grid.edits?.count == 1)
        finish()
    }

    @Test func eachResultKeepsItsChanges() async throws {
        await run("select 1; select 2")
        #expect(server.state.withLock { $0.asked } == 1)
        // Still being typed as the other is picked.
        pane.grid.edit(row: 0, column: 1)
        type("Second")
        func pick(_ index: Int) async throws {
            try self.pick(index)
            await wait { !pane.isBusy }
        }
        try await pick(0)
        #expect(pane.grid.edits?.isEmpty == true && server.state.withLock { $0.asked } == 2)
        #expect(pane.tablesWithUnsavedRows == ["people"])
        try await pick(1)
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("Second") && server.state.withLock { $0.asked } == 2)
        finish()
    }

    /// Settings redraw the grid: what is typed and changed stays.
    @Test func anotherLookKeepsTheChanges() async {
        await run()
        pane.grid.edit(row: 0, column: 1)
        type("Al")
        pane.apply(Appearance())
        #expect(pane.grid.edits?.value(row: 0, column: 1) == .text("Al"))
        finish()
    }
}

extension NSView {
    fileprivate func descendants<Kind: NSView>(_ kind: Kind.Type) -> [Kind] {
        subviews.flatMap { ($0 as? Kind).map { [$0] } ?? [] + $0.descendants(kind) }
    }
}
