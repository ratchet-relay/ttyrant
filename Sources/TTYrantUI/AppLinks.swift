import AppKit
import TTYrantKit

/// Opens `ttyrant://` links, one at a time. Links come from strangers: one
/// that would start anything asks first, and those that come while one is
/// being opened are dropped, so that a page cannot bury the user in dialogs.
@MainActor
final class AppLinks {
    enum Answer { case cancel, type, run }

    /// What the app does for a link, and how it asks. Tests put in their own.
    @MainActor
    struct Actions {
        /// Resumes the session when no pane has it.
        var showSession: @MainActor (String) -> Void
        /// Says whether there is such a page.
        var showSettings: @MainActor (String?) -> Bool
        var showPullRequest: @MainActor (String) -> Void
        /// Finds the URLs of pull requests in a text.
        var pullURLs: @MainActor (String) -> [String] = { _ in [] }
        var showTicket: @MainActor (_ key: String) -> Void
        var newTab: @MainActor (_ folder: String, _ command: String?, _ runs: Bool) -> Void
        var askToOpen: @MainActor (_ folder: String) -> Bool = LinkDialog.askToOpen
        var askToRun: @MainActor (_ command: String, _ folder: String) -> Answer = LinkDialog.askToRun
        var refuse: @MainActor (_ reason: String) -> Void = { Confirm.tell("TTYrant can’t open this link.", detail: $0) }
        /// Whether a dialog of the app's own is open.
        var isAsking: @MainActor () -> Bool = { NSApp.modalWindow != nil }
        var isActive: @MainActor () -> Bool = { NSApp.isActive }
        var activate: @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    }

    private let actions: Actions
    /// The link that started the app, which waits for its windows.
    private var early: URL?
    private var isReady = false
    private(set) var isBusy = false
    /// How long a link waits for the app to come to the front.
    static let patience: TimeInterval = 1

    init(_ actions: Actions) { self.actions = actions }

    /// The windows are there: opens the link that came before them.
    func start() {
        isReady = true
        if let url = early { open([url]) }
        early = nil
    }

    func open(_ urls: [URL]) {
        guard let url = urls.first else { return }
        guard isReady else {
            early = early ?? url
            return
        }
        guard !isBusy, !actions.isAsking() else { return }
        isBusy = true
        actions.activate()
        let deadline = Date().addingTimeInterval(Self.patience)
        // A timer, not a task: a dialog opened from the main queue would hold
        // up everything else that waits there for as long as it is open.
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            let isDue = MainActor.assumeIsolated { self.map { $0.actions.isActive() || Date() > deadline } ?? true }
            guard isDue else { return }
            timer.invalidate()
            MainActor.assumeIsolated {
                self?.follow(url)
                self?.isBusy = false
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func follow(_ url: URL) {
        // Another dialog can have opened since.
        guard !actions.isAsking() else { return }
        do throws(AppLink.Refusal) {
            switch try AppLink(url, pullURLs: actions.pullURLs) {
            case .pullRequest(let url): actions.showPullRequest(url)
            case .ticket(let key): actions.showTicket(key)
            case .session(let id): actions.showSession(id)
            case .settings(let page):
                if !actions.showSettings(page) { actions.refuse("Settings has no such page.") }
            case .open(let folder):
                try AppLink.checkFolder(folder)
                guard actions.askToOpen(folder) else { return }
                // It can have gone while the dialog was open, and the tab
                // would start in the home folder instead.
                try AppLink.checkFolder(folder)
                actions.newTab(folder, nil, false)
            case .command(let command, let folder):
                try AppLink.checkFolder(folder)
                let answer = actions.askToRun(command, folder)
                guard answer != .cancel else { return }
                try AppLink.checkFolder(folder)
                actions.newTab(folder, command, answer == .run)
            }
        } catch {
            actions.refuse(error.reason)
        }
    }
}

/// The questions a link asks. Return and Escape both cancel.
@MainActor
enum LinkDialog {
    static func askToOpen(_ folder: String) -> Bool {
        let alert = alert(
            "Open a new tab in this folder?",
            detail: "A link asks for it. Tools such as direnv can run code when a shell enters a folder.",
            text: folder, note: nil, buttons: ["Open"])
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func askToRun(_ command: String, _ folder: String) -> AppLinks.Answer {
        let alert = alert(
            "Run this command from a link?",
            detail: "Any web page can make such a link. Run the command only if you know what it does.",
            text: command, isCommand: true, note: "In \(folder)", buttons: ["Type It in a New Tab", "Run"])
        return switch alert.runModal() {
        case .alertSecondButtonReturn: .type
        case .alertThirdButtonReturn: .run
        default: .cancel
        }
    }

    static func alert(
        _ message: String, detail: String, text: String, isCommand: Bool = false, note: String?, buttons: [String]
    ) -> NSAlert {
        let alert = NSAlert.ttyrant()
        alert.messageText = message
        alert.informativeText = detail
        // AppKit gives a button of this name Escape, and no button Return.
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        for title in buttons { alert.addButton(withTitle: title).keyEquivalent = "" }
        alert.accessoryView = LinkTextView(text: text, isCommand: isCommand, note: note, cancel: cancel)
        alert.layout()
        alert.window.initialFirstResponder = cancel
        return alert
    }
}

/// What a link asks to run or open: all of it, scrolling when it is long.
final class LinkTextView: NSView {
    static let width: CGFloat = 400
    static let maxHeight: CGFloat = 160
    let scroll = NSScrollView()
    private weak var cancel: NSButton?

    init(text: String, isCommand: Bool = false, note: String?, cancel: NSButton) {
        self.cancel = cancel
        super.init(frame: .zero)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 0))
        view.isEditable = false
        view.isRichText = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .part(.text)
        view.backgroundColor = ChromeColors.shared.panel
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.string = text
        if isCommand {
            // Not comments: at a prompt, zsh runs what comes after a `#`.
            for token in BashSyntax().read(text) where token.kind != .comment {
                view.textStorage?.addAttribute(.foregroundColor, value: NSColor(ChromeColors.shared.code.color(token.kind)), range: token.range)
            }
        }
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        // Its bar stays in sight, so that nobody misses that there is more.
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = true

        var height: CGFloat = 0
        if let note {
            let label = NSTextField(wrappingLabelWithString: note)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.isSelectable = false
            label.preferredMaxLayoutWidth = Self.width
            let size = label.sizeThatFits(NSSize(width: Self.width, height: .greatestFiniteMagnitude))
            label.frame = NSRect(x: 0, y: 0, width: Self.width, height: ceil(size.height))
            addSubview(label)
            height = label.frame.height + 6
        }
        scroll.frame = NSRect(x: 0, y: height, width: Self.width, height: Self.maxHeight)
        scroll.tile()
        if let container = view.textContainer, let layout = view.layoutManager {
            layout.ensureLayout(for: container)
            let needed = ceil(layout.usedRect(for: container).height) + 2 * view.textContainerInset.height
            scroll.frame.size.height = min(needed + 2, Self.maxHeight)
        }
        addSubview(scroll)
        frame = NSRect(x: 0, y: 0, width: Self.width, height: scroll.frame.maxY)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Return is the Cancel button's own key, and it can have only one.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1b}", let cancel else {
            return super.performKeyEquivalent(with: event)
        }
        cancel.performClick(nil)
        return true
    }
}
