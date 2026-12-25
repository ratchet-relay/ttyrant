import AppKit
import SwiftUI
import TTYrantKit

/// An editor for a bash script, in color. It completes commands, variables,
/// a macro's arguments and paths: Tab fills one in.
struct BashEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String
    /// What `{$` can be followed by.
    var arguments: [MacroArgument] = []
    let colors: SQLColors
    let font: NSFont
    let textColor: NSColor
    /// Of the pane it is in; its own stands out from it, to look like a place to write.
    let background: NSColor

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let view = BashTextView()
        view.fill(scroll)
        view.setAccessibilityLabel(label)
        view.shellNames = .standard
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? BashTextView else { return }
        let binding = $text
        view.onEdit = { [weak view] in
            guard let view, binding.wrappedValue != view.string else { return }
            binding.wrappedValue = view.string
        }
        if view.string != text {
            view.string = text
            // What it could undo was in the text before.
            view.undoManager?.removeAllActions()
        }
        view.arguments = arguments
        view.insertionPointColor = textColor
        view.look = .init(font: font, text: textColor, colors: colors)
        view.standOut(from: background, text: textColor, numbers: view.lineNumbers)
    }
}

final class BashTextView: CodeTextView {
    struct Look: Equatable {
        var font: NSFont
        var text: NSColor
        var colors: SQLColors
    }

    var onEdit: (() -> Void)?
    var look: Look? { didSet { if look != oldValue || string != colored { highlight() } } }
    private(set) var lineNumbers: LineNumbers?
    /// Where `~` is; tests have their own.
    var home = NSHomeDirectory()
    var arguments: [MacroArgument] = []
    /// The programs and variables of the user's shell. Without it, only what
    /// the script and bash have is offered.
    var shellNames: ShellNames?

    /// The text as last colored.
    private var colored: String?
    // Undoing here is not to undo what was typed in a field beside it.
    private let ownUndoManager = UndoManager()
    override var undoManager: UndoManager? { ownUndoManager }
    /// The Edit menu's. The window has these too, but undoes only what is in
    /// its own manager.
    @objc func undo(_ sender: Any?) { undoManager?.undo() }
    @objc func redo(_ sender: Any?) { undoManager?.redo() }

    private(set) lazy var completions: CompletionPopup = {
        let popup = CompletionPopup()
        popup.onAccept = { [weak self] in self?.acceptCompletion() }
        return popup
    }()
    private(set) var folder = FolderListing()
    /// Between a change being allowed and made, when the cursor moves with it.
    private var isEditing = false
    /// While text goes in, which scrolls to the cursor after the change is made.
    private var isInserting = false
    /// During a change that is not to open the list, such as filling in a name.
    private var keepsListClosed = false
    /// Where the name starts whose completions were dismissed: they stay away until another is typed.
    private var dismissed: Int?

    /// Makes it a plain editor that scrolls in `scroll`.
    func fill(_ scroll: NSScrollView) {
        isRichText = false
        allowsUndo = true
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undidOrRedid), name: name, object: ownUndoManager)
        }
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        smartInsertDeleteEnabled = false
        textContainerInset = NSSize(width: 6, height: 4)
        scrollSideways(in: scroll)
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        lineNumbers = LineNumbers(for: self, in: scroll)
    }

    override func setFrameSize(_ size: NSSize) { super.setFrameSize(filling(size)) }

    // MARK: Editing

    override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        isEditing = super.shouldChangeText(in: range, replacementString: replacementString)
        return isEditing
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        isInserting = true
        super.insertText(string, replacementRange: replacementRange)
        isInserting = false
        keepByItsWord(completions)
    }

    override func didChangeText() {
        super.didChangeText()
        isEditing = false
        highlight()
        guard !hasMarkedText() else { return }
        onEdit?()
        if !keepsListClosed { complete(isAsked: false) }
    }

    /// Undo and redo can change the text without saying so.
    @objc private func undidOrRedid(_ notification: Notification) { if string != colored { didChangeText() } }

    private func highlight() {
        guard let storage = textStorage, let look, !hasMarkedText() else { return }
        storage.beginEditing()
        storage.setAttributes([.font: look.font, .foregroundColor: look.text], range: NSRange(location: 0, length: storage.length))
        for mark in BashText(string).marks where NSMaxRange(mark.range) <= storage.length {
            storage.addAttribute(.foregroundColor, value: look.colors.color(mark.kind), range: mark.range)
        }
        storage.endEditing()
        typingAttributes = [.font: look.font, .foregroundColor: look.text]
        colored = string
        lineNumbers?.textChanged()
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(moveUp(_:)) where completions.isOpen: completions.move(by: -1)
        case #selector(moveDown(_:)) where completions.isOpen: completions.move(by: 1)
        case #selector(cancelOperation(_:)) where completions.isOpen:
            dismissed = completions.completion?.range.location
            completions.close()
        case #selector(insertTab(_:)):
            if completions.isOpen { return acceptCompletion() }
            if !complete(isAsked: true) { super.doCommand(by: selector) }
        case #selector(insertNewline(_:)):
            // Always a new line, whatever is listed.
            completions.close()
            super.doCommand(by: selector)
        default: super.doCommand(by: selector)
        }
    }

    override func insertBacktab(_ sender: Any?) {
        keepsListClosed = true
        super.insertBacktab(sender)
        keepsListClosed = false
    }

    // MARK: Completing

    override func closeCompletions() { completions.close() }

    /// Option-Escape or F5.
    override func complete(_ sender: Any?) {
        if !complete(isAsked: true) { NSSound.beep() }
    }

    private var path: BashPath? {
        let cursor = selectedRange()
        guard cursor.length == 0, !hasMarkedText(), !MacroPlaceholder.isBeingWritten(at: cursor.location, of: string) else { return nil }
        return BashPath.at(cursor.location, in: string, home: home)
    }

    private var name: BashName? {
        let cursor = selectedRange()
        guard cursor.length == 0, !hasMarkedText() else { return nil }
        return BashName.at(cursor.location, in: string)
    }

    /// Lists what the name or path at the cursor can go on with. When asked, a
    /// single one is filled in. False when there is nothing to complete there.
    @discardableResult
    private func complete(isAsked: Bool) -> Bool {
        if isAsked { dismissed = nil }
        if let name { return complete(name, isAsked: isAsked) }
        guard let path, isAsked || !path.isPlainWord else {
            // Another word: its list may open.
            dismissed = nil
            completions.close()
            return false
        }
        guard path.range.location != dismissed, window?.firstResponder === self else {
            completions.close()
            return false
        }
        dismissed = nil
        folder.read(path.directory) { [weak self] entries in
            // Reading may have taken a while.
            guard let self, self.path == path, let window, window.firstResponder === self else { return }
            show(entries, for: path, in: window, isAsked: isAsked)
        }
        return true
    }

    private func complete(_ name: BashName, isAsked: Bool) -> Bool {
        guard isAsked || name.range.location != dismissed, window?.firstResponder === self else {
            completions.close()
            return false
        }
        let isOffered = show(name, isAsked: isAsked)
        shellNames?.refresh(for: self) { [weak self] in
            // The list as it is stays once a row in it was chosen, or it was sent away.
            guard let self, self.name == name, name.range.location != dismissed, window?.firstResponder === self,
                completions.isOpen ? completions.selected == completions.completion?.items.first : !isOffered
            else { return }
            show(name, isAsked: false)
        }
        return isOffered
    }

    /// A name written out already is listed too, which says that there is one.
    /// False when there is nothing to list or, when asked, to add.
    @discardableResult
    private func show(_ name: BashName, isAsked: Bool) -> Bool {
        let found = name.items(programs: shellNames?.programs ?? [], exported: shellNames?.exported ?? [], arguments: arguments)
        let items = found.prefix(SQLCompletion.limit).map {
            SQLCompletion.Item(kind: .init($0.kind), title: $0.name, detail: $0.detail, text: $0.written)
        }
        guard let look, let window, let first = items.first, !(isAsked && items.count == 1 && first.text == name.typed) else {
            completions.close()
            return false
        }
        if isAsked, items.count == 1 {
            fill(first, in: name.range)
            return true
        }
        completions.show(
            SQLCompletion(range: name.range, typed: name.typed, items: items),
            at: firstRect(forCharacterRange: NSRange(location: name.range.location, length: 0), actualRange: nil),
            of: window, font: look.font, background: backgroundColor, colors: look.colors)
        return true
    }

    private func show(_ entries: [FolderListing.Entry], for path: BashPath, in window: NSWindow, isAsked: Bool) {
        let cursor = selectedRange().location
        let next = cursor < string.utf16.count ? (string as NSString).substring(with: NSRange(location: cursor, length: 1)).first : nil
        let items = entries.lazy.filter { entry in
            entry.name.range(of: path.typed, options: [.anchored, .caseInsensitive]) != nil || path.typed.isEmpty
        }.filter { entry in
            (entry.isFolder || !path.takesOnlyFolders) && (!entry.name.hasPrefix(".") || path.typed.hasPrefix("."))
        }.compactMap { entry in
            path.written(entry.name, isFolder: entry.isFolder, before: next).map {
                SQLCompletion.Item(kind: entry.isFolder ? .folder : .file, title: entry.name + (entry.isFolder ? "/" : ""), text: $0)
            }
        }.prefix(SQLCompletion.limit)
        // One written out already has nothing to add.
        let written = (string as NSString).substring(with: path.range)
        guard let look, let first = items.first, !(items.count == 1 && first.text == written) else {
            completions.close()
            guard isAsked, items.isEmpty else { return }
            // A word that is no path: Tab is a tab.
            return path.isPlainWord ? insertText("\t", replacementRange: selectedRange()) : NSSound.beep()
        }
        if isAsked, items.count == 1 { return fill(first, in: path.range) }
        completions.show(
            SQLCompletion(range: path.range, typed: written, items: Array(items)),
            at: firstRect(forCharacterRange: NSRange(location: path.range.location, length: 0), actualRange: nil),
            of: window, font: look.font, background: backgroundColor, colors: look.colors)
    }

    private func acceptCompletion() {
        guard let completion = completions.completion, let item = completions.selected else { return }
        // To the letter: `$home` is not `$HOME`.
        if item.text == completion.typed { return completions.close() }
        fill(item, in: completion.range)
    }

    /// After a folder, the list goes on with what is in it.
    private func fill(_ item: SQLCompletion.Item, in range: NSRange) {
        completions.close()
        guard NSMaxRange(range) <= (string as NSString).length else { return }
        // Undone by itself, leaving what was typed.
        breakUndoCoalescing()
        keepsListClosed = item.kind != .folder && item.kind != .file
        insertText(item.text, replacementRange: range)
        keepsListClosed = false
        breakUndoCoalescing()
    }

    // MARK: Closing the list

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        // The cursor went elsewhere.
        if !isEditing { completions.close() }
    }

    override func becomeFirstResponder() -> Bool {
        // Asking the shell takes a while: it starts before anything is typed.
        shellNames?.refresh()
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        completions.close()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        completions.close()
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSView.boundsDidChangeNotification] {
            center.removeObserver(self, name: name, object: nil)
        }
        guard let newWindow else { return }
        center.addObserver(self, selector: #selector(leave), name: NSWindow.didResignKeyNotification, object: newWindow)
        center.addObserver(self, selector: #selector(leave), name: NSWindow.didResizeNotification, object: newWindow)
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(leave), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    /// The list would no longer be by its word.
    @objc private func leave() { if !isEditing, !isInserting { completions.close() } }
}

extension SQLCompletion.Item.Kind {
    init(_ kind: BashName.Item.Kind) {
        self =
            switch kind {
            case .function: .function
            case .builtin: .keyword
            case .program: .program
            case .variable: .variable
            case .argument: .argument
            }
    }
}

/// Reads folders off the main thread: one on a network can take long.
@MainActor
final class FolderListing {
    struct Entry: Equatable, Sendable {
        var name: String
        var isFolder: Bool
    }

    private var last: (path: String, entries: [Entry], at: ContinuousClock.Instant)?
    /// The folder being read, and what is to have it: only the last to ask.
    private var reading: [String: (@MainActor ([Entry]) -> Void)] = [:]
    /// False once everyone who asked has been answered.
    var isReading: Bool { !reading.isEmpty }

    /// Answers at once for the folder just read, as with each key typed. One
    /// that cannot be read is empty.
    func read(_ path: String, then: @escaping @MainActor ([Entry]) -> Void) {
        if let last, last.path == path, last.at.duration(to: .now) < .seconds(5) { return then(last.entries) }
        let isReading = reading[path] != nil
        reading[path] = then
        guard !isReading else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let entries = Self.entries(in: path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.last = (path, entries, .now)
                self.reading.removeValue(forKey: path)?(entries)
            }
        }
    }

    nonisolated static func entries(in path: String) -> [Entry] {
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let found = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return found.map { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var isFolder = values?.isDirectory ?? false
            if values?.isSymbolicLink == true {
                isFolder = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            }
            return Entry(name: url.lastPathComponent, isFolder: isFolder)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension SQLColors {
    /// The same palette for a script.
    func color(_ kind: BashText.Mark.Kind) -> NSColor {
        switch kind {
        case .keyword: keyword
        case .command: typeName
        case .flag: quotedIdentifier
        case .string: string
        case .variable: number
        case .comment: comment
        case .placeholder: parameter
        }
    }
}
