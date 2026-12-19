import AppKit

/// One tab: a window holding a tree of panes. Tabs are native window tabs,
/// so dragging, reordering and tearing off come from AppKit.
@MainActor
final class TerminalWindowController: NSWindowController, NSWindowDelegate {
    let container: SplitContainerView
    private weak var app: AppDelegate?
    private var responderObservation: NSKeyValueObservation?

    init(directory: String?, app: AppDelegate) {
        let pane = TerminalPane(directory: directory)
        container = SplitContainerView(pane: pane)
        self.app = app

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.tabbingMode = .automatic
        window.tabbingIdentifier = "ttyrant.terminal"
        window.isReleasedWhenClosed = false
        window.contentView = container
        super.init(window: window)
        window.delegate = self

        wire(pane)
        pane.engine.viewDidAttach()
        window.makeFirstResponder(pane.view)
        responderObservation = window.observe(\.firstResponder) { [weak self] _, _ in
            Task { @MainActor in self?.updateTitle() }
        }
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func wire(_ pane: TerminalPane) {
        pane.onTitleChange = { [weak self] in self?.updateTitle() }
        pane.onExit = { [weak self] pane in self?.remove(pane) }
    }

    private func updateTitle() {
        window?.title = container.activePane?.title ?? "Shell"
    }

    func split(_ direction: SplitContainerView.Direction) {
        let pane = TerminalPane(directory: container.activePane?.currentDirectory)
        wire(pane)
        container.split(direction, adding: pane)
        updateTitle()
    }

    func closeActivePane() {
        guard let pane = container.activePane else { return }
        if pane.hasForegroundJob,
            !Confirm.ask("Close this pane?", detail: "A command is still running in it.", button: "Close")
        {
            return
        }
        remove(pane)
    }

    private func remove(_ pane: TerminalPane) {
        if container.close(pane) {
            updateTitle()
        } else {
            window?.close()
        }
    }

    /// Panes that are running a command right now.
    var busyPaneCount: Int {
        container.orderedPanes.filter(\.hasForegroundJob).count
    }

    // The "+" button in the tab bar.
    override func newWindowForTab(_ sender: Any?) {
        app?.perform(.newTab)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let busy = busyPaneCount
        guard busy > 0 else { return true }
        let detail = busy == 1 ? "A command is still running in it." : "\(busy) panes are still running commands."
        return Confirm.ask("Close this tab?", detail: detail, button: "Close")
    }

    func windowWillClose(_ notification: Notification) {
        responderObservation = nil
        container.orderedPanes.forEach { $0.terminate() }
        app?.windowClosed(self)
    }
}

@MainActor
enum Confirm {
    static func ask(_ message: String, detail: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
