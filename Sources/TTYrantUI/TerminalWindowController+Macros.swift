import AppKit
import TTYrantKit

/// Macros in a window: the tabs that edit them and the dialog that runs one.
extension TerminalWindowController {
    func wireMacrosPanel() {
        macrosModel.onHide = { [weak self] in self?.hidePanel(Self.macrosPanel) }
        macrosModel.onNew = { [weak self] in self?.newMacro() }
        macrosModel.onRun = { [weak self] in self?.showMacroSheet($0) }
        macrosModel.onEdit = { [weak self] in self?.editMacro($0) }
        macrosModel.onDuplicate = { [weak self] in
            if let copy = self?.app?.macros.duplicate($0) { self?.editMacro(copy.id) }
        }
        macrosModel.onDelete = { [weak self] in self?.deleteMacro($0) }
    }

    /// Asks which type to make, then opens its editor.
    func newMacro() {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        var end: () -> Void = {}
        let sheet = NewMacroSheet.window(
            choose: { [weak self] in
                end()
                self?.editMacro(nil, kind: $0)
            },
            cancel: { [weak self] in
                end()
                self?.focusActivePane()
            })
        end = { [weak window, weak sheet] in if let sheet { window?.endSheet(sheet) } }
        window.beginSheet(sheet)
    }

    /// Opens a macro in an editor tab, or a new one for nil, or brings forward
    /// the tab it is in, in whatever window.
    func editMacro(_ id: String?, kind: Macro.Kind = .command) {
        if let id, app?.allWindows(first: self).contains(where: { $0.reveal(macro: id) }) == true { return }
        open(
            MacroPane(
                model: MacroEditorModel(id: id, kind: kind, store: app?.macros, connections: app?.connections),
                appearance: app?.appearance ?? Appearance()))
    }

    func reveal(macro id: String) -> Bool {
        guard let pane = macroPane(id) else { return false }
        show(pane)
        return true
    }

    private func macroPane(_ id: String) -> PaneID? {
        layout.panes.first { (panes[$0] as? MacroPane)?.model.draft.id == id }
    }

    /// Asks for the arguments, then runs the macro in a new tab. Asks nothing
    /// where the user turned that off, unless something is in the way of running it.
    func showMacroSheet(_ id: String) {
        guard let window, window.attachedSheet == nil, let macro = app?.macros.saved[id] else { return NSSound.beep() }
        let model = MacroRunModel(macro: macro, connections: app?.connections)
        model.colors = app.map { SQLColors($0.appearance) }
        if let direct = macro.direct, model.placeProblem == nil {
            model.runsNow = direct == .run
            model.onRun = { [weak self] in self?.run(macro, $0) }
            return model.run()
        }
        let sheet = MacroRunSheet.window(model)
        let end: () -> Void = { [weak window] in window?.endSheet(sheet) }
        model.onCancel = { [weak self] in
            end()
            self?.focusActivePane()
        }
        model.onEdit = { [weak self] in
            end()
            self?.editMacro(id)
        }
        model.onRun = { [weak self] run in
            if run.skipsDialog { self?.skipDialog(of: id, start: run.runsNow ? .run : .fill) }
            self?.run(macro, run)
            // Last: it takes a quarter of a second, in which the tab's shell can start.
            end()
        }
        window.beginSheet(sheet)
    }

    /// Runs a macro from its editor as it is written there, once its values are entered.
    func tryMacro(_ macro: Macro, from editor: MacroEditorModel) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        let model = MacroRunModel(macro: macro, connections: app?.connections, isTrial: true)
        model.colors = app.map { SQLColors($0.appearance) }
        model.values = editor.lastValues.filter { value in model.fields.contains { $0.id == value.key } }
        guard !model.fields.isEmpty else {
            model.onRun = { [weak self] in self?.run(macro, $0) }
            return model.run()
        }
        let sheet = MacroRunSheet.window(model)
        // The keyboard goes back to where it was in the editor.
        model.onCancel = { [weak window] in window?.endSheet(sheet) }
        model.onRun = { [weak self, weak window, weak editor, unowned model] in
            let secrets = Set(model.fields.filter(\.isSecret).map(\.id))
            editor?.lastValues = model.values.filter { !secrets.contains($0.key) }
            self?.run(macro, $0)
            window?.endSheet(sheet)
        }
        window.beginSheet(sheet)
    }

    private func run(_ macro: Macro, _ run: MacroRunModel.Run) {
        if let query = macro.query {
            newQueryTab(
                connection: query.connection, database: query.database, schema: query.schema, text: run.line, runs: run.runsNow)
        } else {
            do {
                // One line left at the prompt can be changed there.
                let isLeft = !run.runsNow && !run.line.contains(where: \.isNewline)
                let command = isLeft ? run.line : try MacroScript.command(running: run.line, name: macro.name)
                newTab(
                    directory: activePane?.currentDirectory, startupCommand: command, runs: run.runsNow,
                    extraEnvironment: run.environment)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    /// Saves it with the macro, and in its editor, whose other changes stay as they are.
    private func skipDialog(of id: String, start: Macro.Start) {
        guard let app, var macro = app.macros.saved[id] else { return }
        macro.start = start
        app.macros.save(macro)
        for window in app.allWindows(first: self) {
            if let pane = window.macroPane(id) { (window.panes[pane] as? MacroPane)?.model.draft.start = start }
        }
    }

    private func deleteMacro(_ id: String) {
        guard let app, let macro = app.macros.saved[id],
            confirm("Delete “\(macro.name)”?", "You can’t undo this.", "Delete")
        else { return }
        app.macros.remove(id)
        for window in app.allWindows(first: self) {
            if let pane = window.macroPane(id) { window.panes[pane]?.onClose?() }
        }
    }
}
