import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

@MainActor
@Suite struct MacroUITests {
    private let app = AppDelegate(connections: ConnectionStore(secrets: NoSecrets(), fileURL: nil))
    private let window: TerminalWindowController
    private let macro = Macro(
        id: "m", name: "Export",
        command: MacroCommand(
            text: "/bin/echo --out={$out} --date {$when} {$loud}",
            arguments: [
                MacroArgument(id: "out", name: "Output folder", variable: "out"),
                MacroArgument(id: "when", name: "Date", variable: "when", value: .shell, isRequired: false),
                MacroArgument(id: "loud", name: "Verbose", variable: "loud", value: .flag, flag: "--verbose"),
            ]))

    init() {
        window = TerminalWindowController(app: app, docks: [:])
        window.confirm = { _, _, _ in true }
        app.macros.save(macro)
    }

    /// Not by the terminal as well, before the shell's line editor has started.
    @Test func aStartupCommandIsShownOnce() async throws {
        let pane = TerminalPane(id: PaneID(), directory: "/tmp", appearance: Appearance(), startupCommand: "echo on''ce")
        defer { pane.terminate() }
        // In a window, for the shell to know how wide the terminal is: a long
        // prompt makes the command wrap.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.contentView?.layoutSubtreeIfNeeded()
        var shown = ""
        for _ in 0..<200 where !shown.contains("once") {
            try await Task.sleep(for: .milliseconds(25))
            shown = pane.engine.transcript(maxLines: 100) ?? ""
        }
        #expect(shown.contains("once"))
        #expect(shown.components(separatedBy: "echo on''ce").count == 2, "\(shown.debugDescription)")
    }

    private var editors: [MacroPane] { window.layout.panes.compactMap { window.panes[$0] as? MacroPane } }

    @Test func aRequiredValueIsAskedForBeforeRunning() {
        let model = MacroRunModel(macro: macro)
        var ran: [String] = []
        model.onRun = { ran.append("\($0.line) \($0.runsNow)") }
        #expect(model.problem(model.fields[0]) == nil)
        model.run()
        #expect(ran.isEmpty)
        #expect(model.problem(model.fields[0]) != nil)
        #expect(model.problem(model.fields[1]) == nil)
        model.values = ["out": "my files", "when": "now", "loud": MacroArgument.on]
        model.runsNow = false
        model.run()
        #expect(ran == ["/bin/echo --out='my files' --date now --verbose false"])
    }

    private var withSecret: Macro {
        Macro(
            name: "Login",
            command: MacroCommand(
                text: "/bin/echo --token={$t}", arguments: [MacroArgument(id: "t", name: "Token", variable: "t", value: .secret)]))
    }

    @Test func aSecretGoesToTheTabBesideTheCommand() {
        let model = MacroRunModel(macro: withSecret)
        model.values["t"] = "s3cret"
        var run: MacroRunModel.Run?
        model.onRun = { run = $0 }
        model.run()
        #expect(run?.line == "/bin/echo --token=\"$TTYRANT_SECRET_1\"")
        #expect(run?.environment == ["TTYRANT_SECRET_1": "s3cret"])
    }

    @Test func aPanesShellHasTheSecretInItsEnvironment() async throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: made) }
        let pane = TerminalPane(
            id: PaneID(), directory: "/tmp", appearance: Appearance(),
            startupCommand: "printf %s \"$TTYRANT_SECRET_1\" > \(made.path)", extraEnvironment: ["TTYRANT_SECRET_1": "not a real one"])
        defer { pane.terminate() }
        for _ in 0..<150 {
            if let text = try? String(contentsOf: made, encoding: .utf8), !text.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try String(contentsOf: made, encoding: .utf8) == "not a real one")
    }

    @Test func aScriptRunsFromAFileOfItsOwn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (text, output) in [
            ("cd /usr && pwd\necho \"${BASH_VERSION:+bash}\"", "/usr\nbash\n"), ("#!/bin/cat\nhi", "#!/bin/cat\nhi\n"),
        ] {
            let command = try MacroScript.command(running: text, name: "It's a \"test\" / 1", in: folder)
            #expect(command.hasSuffix("/it-s-a-test-1.sh"))
            let path = String(command[command.firstIndex(of: "/")!...])
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o700)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == output)
            process.waitUntilExit()
        }
    }

    @Test func anEditorSavesAndIsBroughtForwardAgain() throws {
        window.editMacro("m")
        window.editMacro("m")
        let pane = try #require(editors.first)
        #expect(editors.count == 1)
        #expect(pane.title == "Export")
        pane.model.draft.name = "Export all"
        #expect(pane.title == "• Export all")
        window.saveActiveQuery()
        #expect(app.macros.saved["m"]?.name == "Export all")
        #expect(pane.title == "Export all")
        pane.model.draft.command.text = ""
        #expect(!pane.model.save())
        #expect(app.macros.saved["m"]?.command.text == macro.text)
    }

    @Test func closingAnEditedMacroAsks() throws {
        window.editMacro("m")
        var asked: [String] = []
        window.queryPrompts.discardMacro = {
            asked.append($0)
            return false
        }
        #expect(window.offerToSave(window.layout.panes))
        editors[0].model.draft.name = "Other"
        #expect(!window.offerToSave(window.layout.panes))
        #expect(asked == ["Other"])
    }

    @Test func anEditorComesBackWithItsChanges() throws {
        let model = MacroEditorModel(id: "m", store: app.macros)
        let pane = MacroPane(model: model, appearance: Appearance())
        #expect(pane.savedSettings == ["id": "m"])
        model.draft.name = "Changed"
        let back = MacroPane(settings: try #require(pane.savedSettings), store: app.macros, appearance: Appearance())
        #expect(back.model.draft == model.draft)
        #expect(back.model.isEdited)
    }

    @Test func thePanelsKeysMoveRunAndDelete() throws {
        app.macros.save(Macro(id: "a", name: "Another", command: MacroCommand(text: "ls")))
        app.macros.save(queryMacro("select 1"))
        let model = MacrosPanelModel(store: app.macros)
        var (ran, asked): ([String], [String]) = ([], [])
        model.onRun = { ran.append($0) }
        model.onDelete = { asked.append($0) }
        let view = MacrosPanelView.hosted(model)
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = "") throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: host.windowNumber,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        var returned = false
        view.onReturnKeyboard = { returned = true }
        #expect(view.handle(try key(53)) && returned)
        model.selected = "a"
        // Not while the keyboard is elsewhere.
        #expect(!view.performKeyEquivalent(with: try key(51, .command)))
        view.takeKeyboard()
        #expect(view.hasKeyboard)
        #expect(view.performKeyEquivalent(with: try key(51, .command)))
        // Turned down: it stays, selected.
        #expect(asked == ["a"] && model.selected == "a")
        #expect(view.handle(try key(125)) && model.selected == "m")
        #expect(view.handle(try key(36)) && ran == ["m"])
        #expect(view.performKeyEquivalent(with: try key(36, .command)) && ran == ["m", "m"])
        var edited: [String] = []
        model.onEdit = { edited.append($0) }
        #expect(view.performKeyEquivalent(with: try key(14, .command, "e")) && edited == ["m"])
        // Nothing happens to a macro that is folded away.
        model.fold(.command)
        #expect(model.selected == nil && model.listed.map(\.id) == ["q"])
        #expect(!view.performKeyEquivalent(with: try key(51, .command)))
        model.fold(.command)
        model.selected = "m"
        model.onDelete = { [app] in app.macros.remove($0) }
        #expect(view.performKeyEquivalent(with: try key(51, .command)))
        #expect(app.macros.saved["m"] == nil && model.selected == "q")
        #expect(view.performKeyEquivalent(with: try key(51, .command)))
        #expect(model.selected == "a")
    }

    @Test func deletingClosesTheEditor() {
        window.newTab(directory: nil)
        window.editMacro("m")
        window.macrosModel.onDelete("m")
        #expect(app.macros.saved.macros.isEmpty)
        #expect(editors.isEmpty)
    }

    /// The tab's title is asked for amid each change, and reads the model.
    @Test func editingInATabCanReadTheModelAtOnce() throws {
        window.editMacro("m")
        let model = try #require(editors.first).model
        model.draft.command.text = "/bin/echo {$out}"
        #expect(editors[0].title == "• Export")
        model.addArgument()
        model.setVariable("out", to: "folder")
        #expect(model.draft.text == "/bin/echo {$folder}")
        model.moveArgument("out", by: 1)
        #expect(model.draft.arguments.map(\.id).prefix(2) == ["when", "out"])
        model.draft.arguments.removeAll { $0.id == "out" }
        model.startOver()
        #expect(editors[0].title == "Export")

        window.editMacro(nil, kind: .query)
        let query = try #require(editors.last).model
        query.addArgument()
        let id = query.query.arguments[0].id
        query.renameArgument(id, to: "User id")
        query.setVariable(id, to: "u")
        query.query.text = "select {$u}, {$v}"
        query.addArgument(variable: "v")
        query.moveArgument(id, by: 1)
        query.query.arguments.removeAll { $0.id == id }
        query.startOver()
        #expect(!query.isEdited)
    }

    @Test func searchFindsAMacroByNameAndScript() {
        var opened: [String] = []
        let source = MacroSearchSource(store: app.macros, connections: app.connections) { opened.append($0) }
        #expect(source.results(for: SearchQuery("expo")).map(\.title) == ["Export"])
        #expect(source.results(for: SearchQuery("bin/echo")).count == 1)
        #expect(source.results(for: SearchQuery("nothing")).isEmpty)
        source.results(for: SearchQuery("export")).first?.open()
        #expect(opened == ["m"])
    }

    @Test func theDialogIsAsTallAsItsFieldsUpToALimit() throws {
        func height(_ count: Int) throws -> CGFloat {
            let arguments = (0..<count).map { MacroArgument(id: "\($0)", name: "Value \($0)", variable: "v\($0)") }
            let model = MacroRunModel(macro: Macro(name: "x", command: MacroCommand(text: "ls", arguments: arguments)))
            let sheet = NSWindow(contentViewController: NSHostingController(rootView: MacroRunSheet(model: model)))
            sheet.layoutIfNeeded()
            return try #require(sheet.contentView).fittingSize.height
        }
        let (none, one, two, many) = (try height(0), try height(1), try height(2), try height(40))
        #expect(none < one && one < two && two < many)
        // A field and its label, not a gap besides.
        #expect(two - one < 70)
        #expect(many < 640)
    }

    // MARK: Queries

    private func queryMacro(_ text: String, driver: String = "postgres", value: MacroArgument.Value = .text) -> Macro {
        app.connections.save(SavedConnection(id: "c", name: "Shop", driver: driver, values: [:]))
        return Macro(
            id: "q", name: "Orders",
            query: MacroQuery(
                connection: "c", database: "app", schema: driver == "postgres" ? "public" : nil, text: text,
                arguments: [MacroArgument(id: "u", name: "User id", variable: "user_id", value: value)]))
    }

    @Test func eachDatabaseQuotesInItsWay() throws {
        for (driver, value, line) in [
            ("postgres", "it's", "select 'it''s'"), ("mysql", "it's", "select 'it''s'"),
            ("mysql", #"\' or 1=1 -- "#, #"select '\\'' or 1=1 -- '"#),
        ] {
            let model = MacroRunModel(macro: queryMacro("select {$user_id}", driver: driver), connections: app.connections)
            #expect(model.placeProblem == nil)
            model.run()
            model.values["u"] = value
            #expect(model.line == line)
        }
    }

    @Test func aPlaceInAStringOrACommentIsRefused() throws {
        func problem(_ text: String, _ value: MacroArgument.Value = .text) -> String? {
            let place = MacroQueryPlace(queryMacro(text, value: value).query!, app.connections)
            return place.problem(place.query.arguments[0])
        }
        #expect(problem("select {$user_id}::text, f({$user_id})") == nil)
        for text in [
            "select '{$user_id}'", "select '%{$user_id}%'", "select 1 -- {$user_id}", "/* {$user_id} */ select 1", "select \"{$user_id}\"",
            "select $${$user_id}$$", "select E{$user_id}", "select {$user_id}'x'",
        ] {
            #expect(problem(text) != nil, "\(text)")
            #expect(problem(text, .number) != nil, "\(text)")
            #expect(problem(text, .sql) == nil, "\(text)")
        }
    }

    @Test func aQueryNeedsItsConnection() {
        let macro = queryMacro("select {$user_id}")
        app.connections.remove("c")
        let model = MacroRunModel(macro: macro, connections: app.connections)
        var ran = false
        model.onRun = { _ in ran = true }
        model.values["u"] = "1"
        model.run()
        #expect(!ran && model.placeProblem != nil)
    }

    @Test func theVariableFollowsTheNameUntilItIsWritten() throws {
        let model = MacroEditorModel(id: nil, kind: .query, store: app.macros, connections: app.connections)
        #expect(!model.isEdited)
        model.addArgument()
        let id = model.query.arguments[0].id
        model.query.text = "select {$value}"
        model.renameArgument(id, to: "Customer id")
        #expect(model.query.text == "select {$customer_id}")
        model.setVariable(id, to: "")
        #expect(model.query.text == "select {$customer_id}")
        model.setVariable(id, to: "cid")
        #expect(model.query.text == "select {$cid}")
        model.renameArgument(id, to: "Other")
        #expect(model.query.arguments[0].variable == "cid")
        model.addArgument()
        model.addArgument()
        #expect(model.query.arguments.map(\.variable) == ["cid", "value", "value_2"])
    }

    @Test func aQueryIsSavedOnceItIsWhole() {
        let macro = queryMacro("select '{$user_id}'")
        let model = MacroEditorModel(id: nil, draft: macro, store: app.macros, connections: app.connections)
        #expect(!model.save())
        model.query.text = "select {$user_id}, {$more}"
        #expect(!model.save())
        model.addArgument(variable: "more")
        #expect(model.query.arguments[1].name == "More")
        model.query.schema = nil
        #expect(!model.save())
        model.query.schema = "public"
        #expect(model.save())
        #expect(app.macros.saved["q"]?.query == model.query)
    }

    @Test func startingOverGoesBackToWhatIsSaved() {
        let model = MacroEditorModel(id: "m", store: app.macros)
        model.draft.text = "/bin/echo open"
        model.mayDiscard = { _ in false }
        model.startOver()
        #expect(model.isEdited)
        model.mayDiscard = { _ in true }
        model.startOver()
        #expect(!model.isEdited && model.draft == macro)
        let new = MacroEditorModel(id: nil, kind: .query, store: app.macros, connections: app.connections)
        new.addArgument()
        new.startOver()
        #expect(!new.isEdited && new.kind == .query)
        new.query = queryMacro("select 1").query!
        new.startOver()
        #expect(!new.isEdited && new.query == MacroQuery(connection: "c", database: "app", schema: "public"))
    }

    @Test func aNewQueryComesBackAsAQuery() throws {
        let pane = MacroPane(
            model: MacroEditorModel(id: nil, kind: .query, store: app.macros, connections: app.connections), appearance: Appearance())
        let back = MacroPane(settings: try #require(pane.savedSettings), store: app.macros, appearance: Appearance())
        #expect(back.model.kind == .query)
    }

    @Test func aQueryIsColoredBeforeAConnectionIsChosen() {
        let model = MacroEditorModel(id: nil, kind: .query, store: app.macros, connections: app.connections)
        #expect(model.dialect?.keywords.isEmpty == false)
        model.query = queryMacro("select 1", driver: "mysql").query!
        #expect(model.dialect == model.place.driver?.dialect)
    }

    @Test func newMacroAsksForTheType() throws {
        window.macrosModel.onNew()
        let sheet = try #require(window.window?.attachedSheet)
        #expect(sheet.title == "New Macro")
        #expect(editors.isEmpty)
        window.window?.endSheet(sheet)
        window.editMacro(nil, kind: .query)
        window.editMacro(nil, kind: .command)
        #expect(editors.map(\.model.kind) == [.query, .command])
    }

    @Test func runningAQueryOpensAQueryTab() throws {
        app.macros.save(queryMacro("select {$user_id}"))
        window.showMacroSheet("q")
        let sheet = try #require(window.window?.attachedSheet)
        let model = try #require((sheet.contentViewController as? NSHostingController<MacroRunSheet>)?.rootView.model)
        model.values["u"] = "a"
        model.runsNow = false
        model.run()
        let pane = try #require(window.layout.panes.compactMap { window.panes[$0] as? QueryPane }.first)
        let settings = try #require(pane.savedSettings)
        #expect(settings["text"] == "select 'a'")
        #expect(settings["connection"] == "c" && settings["database"] == "app" && settings["schema"] == "public")
    }

    @Test func aQueryIsTriedAsItIsWritten() throws {
        _ = queryMacro("")
        window.editMacro(nil, kind: .query)
        let editor = try #require(editors.first).model
        #expect(!editor.canRun)
        editor.draft.query = MacroQuery(connection: "", text: "select 1")
        editor.queryEditor.onRun?()
        // It says why not, until that changes.
        #expect(editor.problem != nil && queryTabs == 0)
        editor.draft.query = MacroQuery(
            connection: "c", database: "app", schema: "public", text: "select {$a}",
            arguments: [MacroArgument(id: "b", name: "Unused", variable: "b")])
        #expect(editor.problem == nil)
        editor.run()
        #expect(editor.problem != nil && sheetModel == nil && queryTabs == 0)

        editor.query.arguments.append(MacroArgument(id: "a", variable: "a"))
        editor.run()
        let first = try #require(sheetModel)
        #expect(first.isTrial && first.fields.map(\.name) == ["a"])
        first.values["a"] = "it's"
        first.run()
        #expect(queryTabs == 1 && window.window?.attachedSheet == nil)
        #expect(window.panes.values.compactMap { ($0 as? QueryPane)?.savedSettings?["text"] } == ["select 'it''s'"])
        // What was entered is there the next time, and nowhere else.
        editor.run()
        #expect(sheetModel?.values == ["a": "it's"])
        sheetModel?.onCancel()
        let pane = try #require(editors.first)
        #expect(pane.savedSettings?.values.contains { $0.contains("it's") } == false)
        #expect(app.macros.saved.macros.map(\.id) == ["m"])

        editor.query.text = "select 2"
        editor.run()
        #expect(sheetModel == nil && queryTabs == 2)
    }

    @Test func aCommandIsTriedAsItIsWritten() throws {
        window.newTab(directory: nil)
        window.editMacro(nil)
        let editor = try #require(editors.first).model
        #expect(!editor.canRun)
        editor.draft.text = "/bin/echo {$out}\necho {$value}"
        editor.run()
        #expect(editor.problem != nil && sheetModel == nil)
        editor.addArgument(variable: "out")
        editor.addArgument(variable: "value")
        #expect(editor.problem == nil && editor.canRun && editor.isNew)
        editor.draft.arguments[1].value = .secret
        let (out, secret) = (editor.draft.arguments[0].id, editor.draft.arguments[1].id)
        editor.run()
        let model = try #require(sheetModel)
        #expect(model.isTrial && model.fields.map(\.name) == ["Out", "Value"])
        model.values = [out: "a", secret: "hidden"]
        #expect(model.line == "/bin/echo a\necho \"$TTYRANT_SECRET_1\"")
        let tabs = window.layout.panes.count
        model.run()
        #expect(window.layout.panes.count == tabs + 1 && window.window?.attachedSheet == nil)
        #expect(editor.lastValues == [out: "a"])
        #expect(app.macros.saved.macros.map(\.id) == ["m"])
    }

    @Test func commandReturnRunsFromAnywhereInTheTab() throws {
        for macro in [macro, queryMacro("select {$user_id}")] {
            let pane = MacroPane(
                model: MacroEditorModel(id: nil, draft: macro, store: nil, connections: app.connections), appearance: Appearance())
            var tried = 0
            pane.model.onTry = { _ in tried += 1 }
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            let outside = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 50))
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
            host.contentView = content
            content.addSubview(pane.view)
            content.addSubview(outside)
            pane.view.frame = NSRect(x: 0, y: 50, width: 900, height: 550)
            pane.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: host.windowNumber,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
                (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
            }
            // The first field, then the command or the query, each once.
            let field = try #require(views(NSTextField.self, in: pane.view).first { $0.isEditable })
            #expect(host.makeFirstResponder(field) && pane.view.performKeyEquivalent(with: key) && tried == 1)
            let editor = try #require(views(NSScrollView.self, in: pane.view).compactMap { $0.documentView as? NSTextView }.first)
            #expect(host.makeFirstResponder(editor) && pane.view.performKeyEquivalent(with: key) && tried == 2)
            // Not while the keyboard is in another pane.
            #expect(host.makeFirstResponder(outside) && !pane.view.performKeyEquivalent(with: key) && tried == 2)
        }
    }

    private var sheetModel: MacroRunModel? {
        (window.window?.attachedSheet?.contentViewController as? NSHostingController<MacroRunSheet>)?.rootView.model
    }
    private var queryTabs: Int { window.layout.panes.count { window.panes[$0] is QueryPane } }

    @Test func theDialogCanBeTurnedOffAndOnAgain() throws {
        var macro = queryMacro("select 1")
        macro.query?.arguments = []
        app.macros.save(macro)
        window.editMacro("q")
        let editor = try #require(editors.first).model
        editor.draft.name = "Other"

        window.showMacroSheet("q")
        let model = try #require(sheetModel)
        model.runsNow = false
        model.skipsDialog = true
        model.run()
        #expect(app.macros.saved["q"]?.start == .fill && app.macros.saved["q"]?.name == "Orders")
        #expect(editor.draft.start == .fill && editor.draft.name == "Other")
        #expect(queryTabs == 1)

        window.showMacroSheet("q")
        #expect(window.window?.attachedSheet == nil && queryTabs == 2)

        // What is in the way of running it is still said.
        app.connections.remove("c")
        window.showMacroSheet("q")
        #expect(sheetModel != nil && queryTabs == 2)
        sheetModel?.onCancel()
        _ = queryMacro("")

        editor.draft.start = .ask
        #expect(editor.save())
        window.showMacroSheet("q")
        #expect(sheetModel != nil && queryTabs == 2)
        sheetModel?.onCancel()
        #expect(app.macros.saved["q"]?.start == .ask)
    }

    @Test func searchFindsAQueryByItsConnection() {
        app.macros.save(queryMacro("select {$user_id} from orders"))
        let source = MacroSearchSource(store: app.macros, connections: app.connections) { _ in }
        #expect(source.results(for: SearchQuery("shop")).map(\.detail) == ["Shop"])
        #expect(source.results(for: SearchQuery("from orders")).count == 1)
    }

    /// In the window it opens in: that is as small as what is in it lets it be.
    @Test func theOpenDialogShowsItsFieldsAndItsCommand() throws {
        func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
            (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        for macro in [macro, queryMacro("select {$user_id}")] {
            app.macros.save(macro)
            window.showMacroSheet(macro.id)
            let sheet = try #require(window.window?.attachedSheet)
            sheet.appearance = NSAppearance(named: .darkAqua)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            sheet.layoutIfNeeded()
            let content = try #require(sheet.contentView)
            let scrolls = views(NSScrollView.self, in: content)
            #expect(scrolls.count == 2)
            for scroll in scrolls { #expect(scroll.frame.height > 25, "\(scroll.frame)") }
            if let folder = ProcessInfo.processInfo.environment["MACRO_SHOTS"] {
                let drawn = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: drawn)
                // The window's background is not in it.
                let rep = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor(white: 0.15, alpha: 1).setFill()
                content.bounds.fill()
                drawn.draw(
                    in: content.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("sheet-\(macro.id).png"))
            }
            sheetModel?.onCancel()
        }
    }

    /// Draws the views to files, to look at: set `MACRO_SHOTS` to a folder.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACRO_SHOTS"] != nil))
    func drawTheViews() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACRO_SHOTS"]!)
        let editor = MacroPane(model: MacroEditorModel(id: "m", store: app.macros), appearance: Appearance())
        var shown = macro
        shown.command = MacroCommand(
            text: """
                #!/bin/bash
                # Builds and ships it, away from this tab.
                set -euo pipefail
                for region in us eu; do
                  screen -dmS "deploy-$region" ./deploy.sh --out={$out} --token={$t} {$loud} "$region"
                done
                cat <<END
                Started at {$when}. Attach with: screen -r deploy-us
                END
                """,
            arguments: macro.arguments + withSecret.arguments)
        editor.model.draft = shown
        let run = MacroRunModel(macro: shown)
        run.values = ["out": "it's here", "t": "s3cret"]
        run.colors = EditorColors(Appearance())
        var query = queryMacro("select *\nfrom orders\nwhere user_id = {$user_id}\n  and note <> 'x' -- all\n  and total > {$total}", value: .number)
        app.macros.save(query)
        func queryPane() -> MacroPane {
            MacroPane(model: MacroEditorModel(id: nil, draft: query, store: nil, connections: app.connections), appearance: Appearance())
        }
        let small = queryPane()
        for number in 2...6 { query.query?.arguments.append(MacroArgument(name: "Value \(number)", variable: "v\(number)")) }
        let large = queryPane()
        let runQuery = MacroRunModel(macro: app.macros.saved["q"]!, connections: app.connections)
        runQuery.values = ["u": "42"]
        runQuery.colors = EditorColors(Appearance())
        var short = macro
        short.command = MacroCommand(text: "echo {$out}", arguments: [macro.arguments[0]])
        let oneArgument = MacroPane(model: MacroEditorModel(id: nil, draft: short, store: nil), appearance: Appearance())
        let plain = Macro(name: "Pods", command: MacroCommand(text: "ls"), start: .run)
        var plainQuery = app.macros.saved["q"]!
        plainQuery.query?.arguments = []
        let runPlain = MacroRunModel(macro: plain)
        let panel = MacrosPanelModel(store: app.macros)
        panel.selected = "m"
        let trial = MacroRunModel(macro: app.macros.saved["q"]!, connections: app.connections, isTrial: true)
        var light = Appearance()
        light.themeID = Theme.softLight.id
        for (name, view, size) in [
            ("editor-light", MacroPane(model: MacroEditorModel(id: nil, draft: shown, store: nil), appearance: light).view, NSSize(width: 1000, height: 700)),
            ("editor", editor.view, NSSize(width: 1000, height: 1000)),
            ("run", NSHostingView(rootView: MacroRunSheet(model: run)), NSSize(width: 640, height: 400)),
            ("editor-one", oneArgument.view, NSSize(width: 1000, height: 800)),
            ("editor-low", MacroPane(model: editor.model, appearance: Appearance()).view, NSSize(width: 1000, height: 500)),
            ("query", small.view, NSSize(width: 1000, height: 800)),
            ("query-many", large.view, NSSize(width: 1000, height: 800)),
            ("run-query", NSHostingView(rootView: MacroRunSheet(model: runQuery)), NSSize(width: 640, height: 400)),
            ("new", NSHostingView(rootView: NewMacroChooser(choose: { _ in }, cancel: {})), NSSize(width: 640, height: 420)),
            ("run-plain", NSHostingView(rootView: MacroRunSheet(model: runPlain)), NSSize(width: 640, height: 230)),
            ("editor-plain", MacroPane(model: MacroEditorModel(id: nil, draft: plain, store: nil), appearance: Appearance()).view, NSSize(width: 800, height: 400)),
            ("editor-new", MacroPane(model: MacroEditorModel(id: nil, store: nil), appearance: Appearance()).view, NSSize(width: 1000, height: 600)),
            ("query-plain", MacroPane(model: MacroEditorModel(id: nil, draft: plainQuery, store: nil, connections: app.connections), appearance: Appearance()).view, NSSize(width: 800, height: 400)),
            ("query-new", MacroPane(model: MacroEditorModel(id: nil, kind: .query, store: nil, connections: app.connections), appearance: Appearance()).view, NSSize(width: 950, height: 650)),
            ("panel-empty", MacrosPanelView.hosted(MacrosPanelModel(store: MacroStore(fileURL: nil))), NSSize(width: 360, height: 300)),
            ("trial", NSHostingView(rootView: MacroRunSheet(model: trial)), NSSize(width: 640, height: 300)),
            ("panel", MacrosPanelView.hosted(panel), NSSize(width: 300, height: 240)),
        ] as [(String, NSView, NSSize)] {
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let isLight = name.hasSuffix("-light")
            window.appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
            let back = NSBox(frame: NSRect(origin: .zero, size: size))
            back.boxType = .custom
            back.borderWidth = 0
            back.contentViewMargins = .zero
            back.fillColor = NSColor(white: isLight ? 0.95 : 0.16, alpha: 1)
            back.contentView = view
            window.contentView = back
            view.frame = NSRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try #require(back.bitmapImageRepForCachingDisplay(in: back.bounds))
            back.cacheDisplay(in: back.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
    }
}
