import AppKit
import TTYrantKit
import UniformTypeIdentifiers

public enum TTYrantApp {
    /// Runs the app. Does not return.
    @MainActor
    public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [TerminalWindowController] = []
    private let store = KeybindingStore()
    private let appearanceStore = AppearanceStore()
    private lazy var settings = SettingsWindowController(
        keybindings: store, appearance: appearanceStore,
        openFile: { [weak self] url in self?.openInTextEditor(url) })
    private var keyMonitor: Any?
    private var shownProblems: [String] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        store.onChange = { [weak self] in self?.keybindingsChanged() }
        store.start()
        appearanceStore.onChange = { [weak self] in
            guard let self else { return }
            for controller in controllers { controller.apply(appearance) }
        }
        appearanceStore.start()
        rebuildMenu()
        NSWindow.allowsAutomaticWindowTabbing = false
        do {
            try ShellIntegration.standard.install()
        } catch {
            // Panes still work; they only lose the shell integration.
            NSLog("Could not install the shell integration: \(error)")
        }
        openWindow()

        // A menu item carries one shortcut. Bindings that type text, and any
        // further chord for an action, have none, so they are matched here.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let chord = KeyChord(event: event) else { return event }
            if MainActor.assumeIsolated({ ChordRecorder.shared.take(chord) }) { return nil }
            let handled = MainActor.assumeIsolated { self?.handleBindingWithoutMenuItem(chord) ?? false }
            return handled ? nil : event
        }
        NSApp.activate()
        reportProblems()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let busy = controllers.reduce(0) { $0 + $1.busyPaneCount }
        guard busy > 0 else { return .terminateNow }
        let detail = busy == 1 ? "A command is still running in one pane." : "Commands are still running in \(busy) panes."
        return Confirm.ask("Quit TTYrant?", detail: detail, button: "Quit") ? .terminateNow : .terminateCancel
    }

    // MARK: Windows

    var appearance: Appearance { appearanceStore.appearance }

    private var activeController: TerminalWindowController? {
        controllers.first { $0.window === NSApp.keyWindow } ?? controllers.first { $0.window === NSApp.mainWindow }
    }

    /// The pane with the keyboard, when a terminal has it: not while a panel
    /// or another window does.
    private var activePane: TerminalPane? {
        controllers.first { $0.window === NSApp.keyWindow }?.paneWithKeyboard
    }

    @discardableResult
    private func openWindow(topLeft: NSPoint? = nil) -> TerminalWindowController {
        let directory = activeController?.activePane?.currentDirectory
        let controller = makeWindow(topLeft: topLeft)
        controller.newTab(directory: directory)
        return controller
    }

    /// A window with no tabs yet, on screen.
    private func makeWindow(topLeft: NSPoint?) -> TerminalWindowController {
        // A new window opens with the dock as the last one had it.
        let controller = TerminalWindowController(
            app: self, leftDock: activeController?.leftDockState ?? TerminalWindowController.defaultLeftDock)
        controllers.append(controller)
        guard let window = controller.window else { return controller }
        if let topLeft {
            window.setFrameTopLeftPoint(topLeft)
        } else if let anchor = NSApp.keyWindow {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: anchor.frame.minX, y: anchor.frame.maxY)))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        return controller
    }

    // MARK: Moving tabs between windows

    func moveTabToNewWindow(_ id: TabID, from source: TerminalWindowController, at screenPoint: NSPoint) {
        let size = source.window?.frame.size
        guard let (tab, panes) = source.detach(id) else { return }
        let controller = makeWindow(topLeft: TerminalWindowController.topLeft(forTabDroppedAt: screenPoint))
        if let size, let window = controller.window {
            // Keep the panes the size they were.
            let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
            window.setContentSize(window.contentRect(forFrameRect: NSRect(origin: .zero, size: size)).size)
            window.setFrameTopLeftPoint(topLeft)
        }
        controller.adopt(tab, panes: panes)
    }

    func moveTab(_ id: TabID, from source: TerminalWindowController, toWindowOf bar: TabBarView, at index: Int) {
        guard let target = controllers.first(where: { $0.tabBar === bar }), target !== source,
            let (tab, panes) = source.detach(id)
        else { return }
        target.adopt(tab, panes: panes, at: index)
        target.window?.makeKeyAndOrderFront(nil)
    }

    func windowClosed(_ controller: TerminalWindowController) {
        controllers.removeAll { $0 === controller }
    }

    // MARK: Actions

    func perform(_ action: ActionID) {
        switch action {
        case .newWindow: openWindow()
        case .newTab:
            if let controller = activeController {
                controller.newTab(directory: controller.activePane?.currentDirectory)
            } else {
                openWindow()
            }
        case .nextTab: activeController?.selectTab(offset: 1)
        case .previousTab: activeController?.selectTab(offset: -1)
        case .newWorkspace:
            if let controller = activeController {
                controller.newWorkspace(directory: controller.activePane?.currentDirectory)
            } else {
                openWindow()
            }
        case .nextWorkspace: activeController?.selectWorkspace(offset: 1)
        case .previousWorkspace: activeController?.selectWorkspace(offset: -1)
        case .renameWorkspace: activeController?.beginRenamingWorkspace()
        case .closeWorkspace: activeController?.closeSelectedWorkspace()
        case .toggleWorkspacesPanel:
            activeController?.toggleLeftDock(panel: TerminalWindowController.workspacesPanel)
        case .splitRight: activeController?.split(.horizontal)
        case .splitDown: activeController?.split(.vertical)
        case .openInFinder: activeController?.openActiveDirectoryInFinder()
        case .closePane:
            if let controller = controllers.first(where: { $0.window === NSApp.keyWindow }) {
                controller.closeActivePane()
            } else {
                NSApp.keyWindow?.performClose(nil)
            }
        case .focusNextPane: activeController?.focusNeighbor(offset: 1)
        case .focusPreviousPane: activeController?.focusNeighbor(offset: -1)
        case .clear: activePane?.clear()
        case .copy: editAction({ $0.engine.copySelection() }, otherwise: #selector(NSText.copy(_:)))
        case .paste: editAction({ $0.engine.paste() }, otherwise: #selector(NSText.paste(_:)))
        case .selectAll: editAction({ $0.engine.selectAll() }, otherwise: #selector(NSText.selectAll(_:)))
        case .openSettings: settings.show()
        case .openKeybindings:
            store.ensureFileExists()
            openInTextEditor(KeybindingStore.fileURL)
        case .quit: NSApp.terminate(nil)
        }
    }

    /// Opens a file in the app that handles plain text, not the one that
    /// claims its extension (for .json that is often Xcode).
    private func openInTextEditor(_ url: URL) {
        if let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Edit commands go to the terminal, or to whatever else has the keyboard.
    private func editAction(_ terminal: (TerminalPane) -> Void, otherwise selector: Selector) {
        if let pane = activePane {
            terminal(pane)
        } else {
            NSApp.sendAction(selector, to: nil, from: nil)
        }
    }

    @objc private func menuItemChosen(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let action = ActionID(rawValue: name) else { return }
        perform(action)
    }

    private func handleBindingWithoutMenuItem(_ chord: KeyChord) -> Bool {
        switch store.keybindings.bindings[chord] {
        case .sendText(let text):
            guard let pane = activePane else { return false }
            pane.send(text: text)
            return true
        case .action(let action):
            // The chord shown in the menu is left to the menu.
            guard store.keybindings.chord(for: action) != chord else { return false }
            perform(action)
            return true
        case nil:
            return false
        }
    }

    // MARK: Keybindings and menus

    private func keybindingsChanged() {
        rebuildMenu()
        reportProblems()
    }

    private func reportProblems() {
        let problems = store.keybindings.problems
        guard problems != shownProblems else { return }
        shownProblems = problems
        guard !problems.isEmpty, let window = NSApp.keyWindow ?? controllers.first?.window else { return }
        let alert = NSAlert()
        alert.messageText = "Some keybindings were skipped"
        alert.informativeText = problems.joined(separator: "\n")
        alert.beginSheetModal(for: window)
    }

    private func rebuildMenu() {
        let main = NSMenu()
        main.addItem(menu("TTYrant", [.openSettings, nil, .quit]))
        main.addItem(menu("Shell", [.newWindow, .newWorkspace, .newTab, nil, .splitRight, .splitDown, nil, .openInFinder, nil, .closePane]))
        main.addItem(menu("Edit", [.copy, .paste, .selectAll, nil, .clear]))
        main.addItem(menu("View", [.toggleWorkspacesPanel]))
        let window = menu(
            "Window",
            [
                .focusNextPane, .focusPreviousPane, nil, .nextTab, .previousTab, nil,
                .nextWorkspace, .previousWorkspace, nil, .renameWorkspace, .closeWorkspace,
            ])
        main.addItem(window)
        NSApp.mainMenu = main
        NSApp.windowsMenu = window.submenu
    }

    private func menu(_ title: String, _ actions: [ActionID?]) -> NSMenuItem {
        let submenu = NSMenu(title: title)
        for action in actions {
            guard let action else {
                submenu.addItem(.separator())
                continue
            }
            let chord = store.keybindings.chord(for: action)
            let item = NSMenuItem(
                title: action.title, action: #selector(menuItemChosen(_:)),
                keyEquivalent: chord?.menuKeyEquivalent ?? "")
            item.keyEquivalentModifierMask = chord?.menuModifierMask ?? []
            item.target = self
            item.representedObject = action.rawValue
            submenu.addItem(item)
        }
        let item = NSMenuItem()
        item.submenu = submenu
        return item
    }
}
