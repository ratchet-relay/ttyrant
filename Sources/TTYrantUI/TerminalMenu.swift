import AppKit
import TerminalEngine
import TTYrantKit

/// What a right-click in a terminal offers.
extension TerminalPane {
    func terminalEngine(_ engine: any TerminalEngine, menuFor context: TerminalMenuContext) -> NSMenu? {
        let copy = ActionMenuItem(title: "Copy") { engine.copySelection() }
        copy.isEnabled = context.canCopy
        var edit: [NSMenuItem] = [copy, ActionMenuItem(title: "Paste") { engine.paste() }]
        if let output = context.output {
            edit.append(ActionMenuItem(title: "Copy Command Output") {
                guard let text = engine.text(of: output) else { return NSSound.beep() }
                Self.copy(text)
            })
        }
        let groups = [
            addressItems(engine, context), selectionItems(context), edit,
            [
                ActionMenuItem(title: "Split Right") { [weak self] in self?.onSplit?(.horizontal, nil) },
                ActionMenuItem(title: "Split Down") { [weak self] in self?.onSplit?(.vertical, nil) },
            ],
            [ActionMenuItem(title: "Clear") { [weak self] in self?.clear() }],
        ]
        let menu = NSMenu()
        menu.autoenablesItems = false
        for group in groups where !group.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
        return menu
    }

    /// For the address or file under the pointer.
    private func addressItems(_ engine: any TerminalEngine, _ context: TerminalMenuContext) -> [NSMenuItem] {
        switch context.address {
        case .web(let url):
            let open = ActionMenuItem(title: "Open Link") { engine.openLink(url) }
            // A hyperlink's text can say anything; this is where it goes.
            open.toolTip = url.absoluteString
            return [open, ActionMenuItem(title: "Copy Link Address") { Self.copy(url.absoluteString) }]
        case .email(let address):
            return [
                ActionMenuItem(title: "Compose Email") {
                    var mail = URLComponents()
                    mail.scheme = "mailto"
                    mail.path = address
                    if let url = mail.url { NSWorkspace.shared.open(url) }
                },
                ActionMenuItem(title: "Add to Contacts") {
                    guard let card = try? ContactCard.write(email: address), NSWorkspace.shared.open(card) else {
                        NSSound.beep()
                        return
                    }
                },
            ]
        case .file(let path, let isDirectory):
            let url = URL(fileURLWithPath: path, isDirectory: isDirectory)
            let open = ActionMenuItem(title: isDirectory ? "Open in New Tab" : "Open File") { engine.openLink(url) }
            open.toolTip = path
            return [
                open,
                ActionMenuItem(title: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) },
                ActionMenuItem(title: "Copy Path") { Self.copy(path) },
            ]
        case nil:
            return []
        }
    }

    /// For selected text that is not an address.
    private func selectionItems(_ context: TerminalMenuContext) -> [NSMenuItem] {
        guard let selection = context.selection else { return [] }
        switch context.address {
        case .web, .email: return []
        // A folder can be called what a command is; `notes.txt` is no command.
        case .file where selection.contains("."): return []
        case .file, nil: break
        }
        var items: [NSMenuItem] = []
        if let command = ManPage.command(for: selection) {
            // Typed into a running program, it would be that program's input.
            let isBusy = hasForegroundJob
            items.append(ActionMenuItem(title: isBusy ? "Open Man Page in Split" : "Open Man Page") { [weak self] in
                guard let self else { return }
                // A program may have started, or ended, while the menu was open.
                if isBusy || hasForegroundJob { onSplit?(.horizontal, command) } else { runAtPrompt(command) }
            })
        }
        if context.address == nil, let url = WebSearch.url(for: selection) {
            items.append(ActionMenuItem(title: "Search with Google") { NSWorkspace.shared.open(url) })
        }
        return items
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
