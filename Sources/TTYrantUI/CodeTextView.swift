import AppKit
import TTYrantKit

/// An editor of code, in any language: its setup, its look, its own undo
/// history, and what the keys do, such as Return, Shift-Tab, and moving and
/// deleting by the line and the word. `CodeEditorKeysTests` holds every
/// language to the same.
final class CodeTextView: NSTextView {
    private(set) lazy var coloring: CodeColoring = {
        let coloring = CodeColoring(self)
        // A change nobody announced: what was remembered of the text no longer holds.
        coloring.onCharactersChange = { [weak self] in
            guard let self, !isEditing else { return }
            added.forgetAll()
            indented = nil
        }
        coloring.onColored = { [weak self] in self?.problems.markAgain(in: $0) }
        return coloring
    }()
    /// What was selected before the move to the start of a line being made.
    private var movingToLineStart: NSRange?

    // MARK: Setting up

    private(set) var lineNumbers: LineNumbers?

    /// Makes it a plain editor of code that scrolls in `scroll`. One only to
    /// read has no line numbers.
    func fill(_ scroll: NSScrollView, isToRead: Bool = false) {
        isRichText = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        inlinePredictionType = .no
        writingToolsBehavior = .none
        smartInsertDeleteEnabled = false
        textContainerInset = NSSize(width: 6, height: 4)
        scrollSideways(in: scroll)
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        lineNumbers = isToRead ? nil : LineNumbers(for: self, in: scroll)
    }

    /// What AppKit checks the spelling of: nothing. It asks at each change of the selection, even when that is off,
    /// and to copy megabytes of selected text with its attributes takes most of a second. It is of
    /// `NSTextCheckingClient`, which `NSTextView` does not say that it is, so there is nothing to override by name.
    @objc(annotatedSubstringForProposedRange:actualRange:)
    func textToCheck(in range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(filling(size))
        if frame.size != old { problems.layoutChanged() }
    }

    // MARK: The look

    struct Look: Equatable {
        var font: NSFont
        var text: NSColor
        var colors: EditorColors
    }

    /// The font and the colors of the text. Without it the text stays plain.
    var look: Look? {
        didSet {
            guard let look, look != oldValue else { return }
            closeCompletions()
            setBase()
            coloring.colors = look.colors
            highlight()
            placeholderMayHaveChanged()
            problems.layoutChanged()
        }
    }

    /// How many columns wide a tab is in the text now.
    private(set) var tabWidth: Int?

    /// Gives all of the text its font, its color and its tab stops: a tab is
    /// as wide as the language's indent, in spaces of the font.
    private func setBase() {
        guard let look else { return }
        let width = indent.width
        tabWidth = width
        let stops = NSMutableParagraphStyle()
        stops.tabStops = []
        stops.defaultTabInterval = CGFloat(width) * (" " as NSString).size(withAttributes: [.font: look.font]).width
        // To come back to: with a paragraph style in the text, a space or a
        // semicolon in a file of 14,000 lines takes 1.4 ms against 0.65, until
        // the first Return at that place. Accepted on 2026-12-26. Not tried: a
        // layout manager delegate that gives a tab its width, with nothing
        // in the text.
        let style = stops.copy() as? NSParagraphStyle ?? stops
        defaultParagraphStyle = style
        coloring.setBase([.font: look.font, .foregroundColor: look.text, .paragraphStyle: style])
    }

    /// The language is another, or the settings are: a tab may be as wide as
    /// another number of spaces now.
    @objc private func indentMayHaveChanged() {
        guard look != nil, tabWidth != indent.width else { return }
        setBase()
        problems.layoutChanged()
    }

    /// The theme's font and colors, for it and what it scrolls in.
    func apply(_ appearance: Appearance) {
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        look = Look(font: appearance.font, text: text, colors: EditorColors(appearance))
        backgroundColor = appearance.backgroundColor
        insertionPointColor = NSColor(hex: appearance.cursorHex ?? appearance.textHex) ?? text
        enclosingScrollView?.backgroundColor = appearance.backgroundColor
        if let lineNumbers { standOut(from: appearance.backgroundColor, text: text, numbers: lineNumbers) }
    }

    // MARK: The language

    /// How the text is read, and what completes it. Without one the text is
    /// plain. Setting one reads the text again.
    var language: EditorLanguage? {
        didSet {
            closeCompletions()
            coloring.document.syntax = language?.syntax
            indentMayHaveChanged()
            highlight()
            updateHint()
        }
    }

    /// Shown while there is no text. It is a view of its own: a text view that
    /// draws for itself gets AppKit's older text system, where undoing and
    /// moving by line differ.
    var placeholder: String? {
        didSet {
            guard placeholder != oldValue else { return }
            placeholderLabel.stringValue = placeholder ?? ""
            if placeholderLabel.superview == nil { addSubview(placeholderLabel) }
            setAccessibilityPlaceholderValue(placeholder)
            placeholderMayHaveChanged()
        }
    }
    private let placeholderLabel = PlaceholderLabel(labelWithString: "")

    /// Shows it, or hides it, once there is no text, or some.
    private func placeholderMayHaveChanged() {
        placeholderLabel.isHidden = placeholder == nil || !string.isEmpty
        guard !placeholderLabel.isHidden else { return }
        placeholderLabel.font = look?.font ?? font
        placeholderLabel.textColor = (look?.text ?? .textColor).withAlphaComponent(0.4)
        placeholderLabel.sizeToFit()
        // A label's text starts 2 points in.
        placeholderLabel.setFrameOrigin(NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0) - 2, y: textContainerInset.height))
    }

    // MARK: The text

    /// The text is another, by typing or by undoing.
    var onEdit: (() -> Void)?
    override var string: String {
        didSet {
            added.forgetAll()
            indented = nil
            highlight()
        }
    }
    /// The version of the text that was last told of.
    private var told = 0
    /// Between a change being allowed and made, when the cursor moves with it.
    private(set) var isEditing = false

    // Every change passes here, whether it has one range or several, and
    // undo and redo with it.
    override func shouldChangeText(inRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        isEditing = super.shouldChangeText(inRanges: ranges, replacementStrings: replacementStrings)
        if isEditing, let replacementStrings, replacementStrings.count == ranges.count {
            // From the last, as each is where the text has it now.
            let changes = zip(ranges.map(\.rangeValue), replacementStrings).sorted { $0.0.location > $1.0.location }
            for (range, text) in changes {
                added.move(through: range, by: text.utf16.count - range.length)
                problems.move(through: range, to: text.utf16.count)
            }
        }
        // A change after the indentation Return made is what is typed there.
        if isEditing, let made = indented, ranges.contains(where: { $0.rangeValue.location < NSMaxRange(made) }) { indented = nil }
        return isEditing
    }

    override func didChangeText() {
        super.didChangeText()
        isEditing = false
        told = coloring.document.version
        highlight()
        onEdit?()
        if !keepsListClosed { updateCompletions(after: .edit) }
        // After typing it follows the list, which it keeps clear of.
        if !isInserting { updateHint() }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String
        // A key, and not a completion being written.
        if let text, replacementRange.location == NSNotFound {
            finishClosingWord(before: text)
            if typeInPair(text) || typeClosing(text) { return }
        }
        typed = text?.count == 1 ? text?.first : nil
        isInserting = true
        super.insertText(string, replacementRange: replacementRange)
        isInserting = false
        typed = nil
        // The change may have scrolled.
        keepByItsWord(completions)
        updateHint()
    }

    /// Colors what changed, and takes off what marked the text as it was.
    private func highlight() {
        problems.textChanged()
        clearFlash()
        coloring.update()
        lineNumbers?.textChanged()
        placeholderMayHaveChanged()
        checking.update()
    }

    // In a long text, what scrolls into sight gets its colors here.
    override func viewWillDraw() {
        coloring.colorBeforeDrawing()
        super.viewWillDraw()
    }

    // AppKit draws some of what is out of sight ahead of scrolling.
    override func prepareContent(in rect: NSRect) {
        coloring.color(in: rect)
        super.prepareContent(in: rect)
    }

    /// Writes `text` in place of `range` as one change that is undone by
    /// itself, the way a key does: the cursor is set while the change is
    /// made, so that the list of completions stays by its word and the hint
    /// is worked out once, and the view scrolls to it. `key` is the
    /// character that was typed, if one was. `remember` runs once the text
    /// is another. A change that is `quiet` asks for no completions: the
    /// list stays as it is. False when the text may not change.
    @discardableResult
    func change(
        _ range: NSRange, to text: String, selecting selection: NSRange, typed key: Character? = nil, quiet: Bool = false,
        remember: () -> Void = {}
    ) -> Bool {
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: text) else { return false }
        let kept = keepsListClosed
        if quiet { keepsListClosed = true }
        defer { keepsListClosed = kept }
        (typed, isInserting) = (key, true)
        textStorage?.replaceCharacters(in: range, with: text)
        remember()
        setSelectedRange(selection)
        didChangeText()
        (typed, isInserting) = (nil, false)
        // As typing does, which this stands in for: the cursor may be out of sight.
        scrollRangeToVisible(selection)
        keepByItsWord(completions)
        updateHint()
        breakUndoCoalescing()
        return true
    }

    /// Makes the text another, as one edit to undo, of no more than differs.
    func rewrite(as new: String) {
        let (old, new) = (Array(string.unicodeScalars), Array(new.unicodeScalars))
        guard old != new else { return }
        let most = min(old.count, new.count)
        var (start, end) = (0, 0)
        while start < most, old[start] == new[start] { start += 1 }
        while end < most - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        func text(_ scalars: ArraySlice<UnicodeScalar>) -> String {
            var text = String.UnicodeScalarView()
            text.append(contentsOf: scalars)
            return String(text)
        }
        let range = NSRange(location: text(old[..<start]).utf16.count, length: text(old[start..<(old.count - end)]).utf16.count)
        let replacement = text(new[start..<(new.count - end)])
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
    }

    // MARK: Undo

    // An editor's own history: undoing here is not to undo what was typed in
    // another editor of the window, or in a field beside it.
    private lazy var ownUndoManager: UndoManager = {
        let manager = UndoManager()
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undidOrRedid), name: name, object: manager)
        }
        return manager
    }()
    override var undoManager: UndoManager? { ownUndoManager }
    /// The Edit menu's. The window has these too, but undoes only what is in
    /// its own manager.
    @objc func undo(_ sender: Any?) { undoManager?.undo() }
    @objc func redo(_ sender: Any?) { undoManager?.redo() }

    /// Undo and redo can change the text without saying so.
    @objc private func undidOrRedid(_ notification: Notification) {
        if coloring.document.version != told { didChangeText() }
    }

    /// The line that `location` is in, without its line break.
    func lineOfText(at location: Int) -> NSRange {
        var start = 0
        var end = 0
        (string as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: location, length: 0))
        return NSRange(location: start, length: end - start)
    }

    // MARK: The list of completions

    private(set) lazy var completions: CompletionPopup = {
        let popup = CompletionPopup()
        popup.onAccept = { [weak self] in
            guard let self else { return }
            if isListCurrent { acceptCompletion() } else { askAgain(.key) }
        }
        return popup
    }()
    /// While text goes in, which scrolls to the cursor after the change is made.
    private var isInserting = false
    /// The one character being typed.
    private var typed: Character?
    /// During a change that is not to open the list, such as writing a completion.
    private var keepsListClosed = false
    /// Where the word starts whose completions were sent away: they stay
    /// away until another is typed.
    private var dismissed: Int?
    /// The list was asked for, which it stays for as long as it is open.
    private var isAsked = false
    /// How a list is come to: by a change to the text, or by a key that asks.
    private enum Asking { case edit, key, tab }
    /// Counts what was asked, for an answer that comes late.
    private var requests = 0
    /// The key that asked, while the first answer to it is still to come.
    private var awaited: Asking?
    /// The version of the text that the list was shown for.
    private var listedVersion = 0
    /// False while the list is still the one for an earlier text, as the
    /// answer for this one takes a while: what it would write does not fit.
    private var isListCurrent: Bool { listedVersion == coloring.document.version }
    /// Whether the last request listed or wrote something.
    private var wasOffered = false

    func closeCompletions() {
        isAsked = false
        completions.close()
    }

    private func dismissCompletions() {
        dismissed = completions.completion?.range.location
        closeCompletions()
    }

    /// Option-Escape or F5: the list, even with nothing typed.
    override func complete(_ sender: Any?) {
        ask(.key)
        updateHint()
    }

    private func ask(_ asking: Asking) {
        dismissed = nil
        isAsked = true
        updateCompletions(after: asking)
    }

    /// In place of accepting from a list that is not for the text as it is now.
    private func askAgain(_ asking: Asking) {
        closeCompletions()
        ask(asking)
    }

    /// Asks the language what fits at the cursor now, and shows that.
    private func updateCompletions(after asking: Asking) {
        let cursor = selectedRange()
        requests += 1
        awaited = nil
        wasOffered = false
        guard isEditable, let completer = language?.completer, window?.firstResponder === self, !hasMarkedText(), cursor.length == 0
        else {
            closeCompletions()
            return nothingToComplete(asking)
        }
        let request = CodeRequest(
            text: string, cursor: cursor.location, version: coloring.document.version, typed: asking == .edit ? typed : nil,
            asks: asking != .edit, isAsked: isAsked, isListOpen: completions.isOpen)
        let number = requests
        let answer = completer.complete(request) { [weak self] answer in
            // It may have taken a while.
            guard let self, number == requests, request.version == coloring.document.version,
                selectedRange() == NSRange(location: request.cursor, length: 0), window?.firstResponder === self
            else { return }
            takeLater(answer, to: request)
        }
        if case .pending = answer { awaited = asking }
        take(answer, to: request, asking: asking)
    }

    /// The first answer to come after a wait stands for the key that asked.
    /// Any other is news of the same: the list as it is stays once a row in
    /// it was chosen or it was sent away, and nothing is written by itself.
    private func takeLater(_ answer: CodeAnswer, to request: CodeRequest) {
        if let asking = awaited {
            awaited = nil
            return take(answer, to: request, asking: asking)
        }
        guard completions.isOpen ? completions.selected == completions.completion?.items.first : !wasOffered else { return }
        var request = request
        (request.asks, request.isAsked) = (false, false)
        take(answer, to: request, asking: .edit)
        if isHintOpen { updateHint() }
    }

    private func take(_ answer: CodeAnswer, to request: CodeRequest, asking: Asking) {
        switch answer {
        case .pending: break
        case .unchanged: nothingToComplete(asking)
        case .notHere:
            // Another word: its list may open.
            dismissed = nil
            closeCompletions()
            nothingToComplete(asking)
        case .nothing:
            closeCompletions()
            if asking != .edit { NSSound.beep() }
        case .found(let found):
            guard let first = found.items.first else { return take(.nothing, to: request, asking: asking) }
            guard let look, let window, request.isAsked || found.range.location != dismissed else { return closeCompletions() }
            dismissed = nil
            wasOffered = true
            if asking != .edit, language?.fillsInOnlyOne == true, found.items.count == 1 {
                if !accept(first, of: found), asking == .tab { nothingToComplete(.tab) }
                return
            }
            listedVersion = request.version
            completions.show(
                found, at: firstRect(forCharacterRange: NSRange(location: found.range.location, length: 0), actualRange: nil),
                of: window, font: look.font, background: backgroundColor, colors: look.colors)
        }
    }

    /// A key asked where there is nothing to complete: it does what it does
    /// anywhere else.
    private func nothingToComplete(_ asking: Asking) {
        switch asking {
        case .edit: break
        case .key: NSSound.beep()
        case .tab: super.doCommand(by: #selector(insertTab(_:)))
        }
    }

    /// Accepts the one that is selected. False when there was nothing to do.
    @discardableResult
    private func acceptCompletion() -> Bool {
        guard let completion = completions.completion, let item = completions.selected else { return false }
        return accept(item, of: completion)
    }

    /// Closes the list and writes a completion, or only goes past the closing
    /// bracket or quote after one that is written already. False when there was
    /// neither to do.
    private func accept(_ item: CodeCompletions.Item, of completion: CodeCompletions) -> Bool {
        closeCompletions()
        if !completion.isWritten(item) {
            write(item, in: completion.range)
        } else if item.caretPast > 0 {
            goPastClosing(item.caretPast)
        } else {
            return false
        }
        return true
    }

    /// Writes a completion in place of what was typed of it.
    private func write(_ item: CodeCompletions.Item, in range: NSRange) {
        closeCompletions()
        guard NSMaxRange(range) <= (string as NSString).length else { return }
        // Undone by itself, leaving what was typed.
        breakUndoCoalescing()
        keepsListClosed = !item.continues
        insertText(item.text, replacementRange: range)
        keepsListClosed = false
        if item.caretFromEnd > 0 {
            // The cursor goes inside the parentheses that were written.
            let close = selectedRange().location - item.caretFromEnd
            added.add(.init(open: close - 1, close: close))
            setSelectedRange(NSRange(location: close, length: 0))
        } else if item.caretPast > 0 {
            goPastClosing(item.caretPast)
        }
        breakUndoCoalescing()
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        // Command-Period is not for what is showing.
        case #selector(cancelOperation(_:))
        where !completions.isOpen && parameterHint.isOpen && NSApp?.currentEvent?.modifierFlags.contains(.command) != true:
            dismissedHint = parameterHint.hint?.open
            parameterHint.close()
        case #selector(moveUp(_:)) where completions.isOpen: completions.move(by: -1)
        case #selector(moveDown(_:)) where completions.isOpen: completions.move(by: 1)
        case #selector(cancelOperation(_:)) where completions.isOpen: dismissCompletions()
        case #selector(insertTab(_:)) where completions.isOpen && !isListCurrent: askAgain(.tab)
        case #selector(insertTab(_:)) where completions.isOpen:
            // With the word written out already, Tab is a tab. That goes for
            // a language it asks in too: it would only list the same again.
            if !acceptCompletion() { super.doCommand(by: selector) }
        case #selector(insertTab(_:)) where language?.tabAsks == true: ask(.tab)
        case #selector(insertNewline(_:)) where completions.isOpen:
            // With the word written out already, Return is a new line, as
            // it always is where the language says so.
            if language?.returnAccepts == true, isListCurrent, let item = completions.selected, completions.completion?.isWritten(item) == false,
                !item.isGuess || completions.hasMoved {
                acceptCompletion()
            } else {
                closeCompletions()
                super.doCommand(by: selector)
            }
        default: super.doCommand(by: selector)
        }
    }

    override func becomeFirstResponder() -> Bool {
        language?.completer?.prepare()
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        closeCompletions()
        closeHint()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        closeCompletions()
        closeHint()
        let center = NotificationCenter.default
        for name in [
            NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSView.boundsDidChangeNotification,
            EditorLanguages.indentsChanged,
        ] {
            center.removeObserver(self, name: name, object: nil)
        }
        guard let newWindow else { return }
        // The settings may have changed while it was in no window.
        indentMayHaveChanged()
        center.addObserver(self, selector: #selector(indentMayHaveChanged), name: EditorLanguages.indentsChanged, object: nil)
        center.addObserver(self, selector: #selector(windowLeft), name: NSWindow.didResignKeyNotification, object: newWindow)
        center.addObserver(self, selector: #selector(viewMovedAway), name: NSWindow.didResizeNotification, object: newWindow)
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(viewMovedAway), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    /// The list would no longer be by its word. Typing scrolls too, and then
    /// shows it again where the word is.
    @objc private func viewMovedAway() {
        guard !isEditing, !isInserting else { return }
        closeCompletions()
        // It follows its line instead.
        if isHintOpen { updateHint() }
    }

    @objc private func windowLeft() {
        closeCompletions()
        closeHint()
    }

    // MARK: The hint of what a call takes

    let parameterHint = ParameterHintPopup()
    /// Where the call opens whose hint was sent away: it stays away until the
    /// cursor has left the call.
    private var dismissedHint: Int?

    /// Shows what the call at the cursor takes, or nothing outside of one.
    func updateHint() {
        let cursor = selectedRange()
        guard let hinter = language?.hinter, let look, let window, window.firstResponder === self, !hasMarkedText(),
            cursor.length == 0, let hint = hinter.hint(at: cursor.location, in: string)
        else {
            dismissedHint = nil
            return parameterHint.close()
        }
        guard hint.open != dismissedHint else { return parameterHint.close() }
        dismissedHint = nil
        let editor = window.convertToScreen(convert(visibleRect, to: nil))
        func isInView(_ rect: NSRect) -> Bool {
            rect.midY > editor.minY && rect.midY < editor.maxY && rect.minX >= editor.minX - 1 && rect.minX <= editor.maxX + 1
        }
        let caret = caretRect(cursor.location)
        let place: ParameterHintPopup.Place
        let line = lineOfText(at: cursor.location)
        if hint.open >= line.location {
            // By the parenthesis, or the cursor when that has scrolled away.
            guard let anchor = [caretRect(hint.open), caret].first(where: isInView) else { return parameterHint.close() }
            place = .above(anchor)
        } else {
            guard isInView(caret) else { return parameterHint.close() }
            place = .beside(.init(start: line.location, cursor: caret, end: endOfText(around: line), editor: editor))
        }
        parameterHint.show(
            hint, at: place, avoiding: completions.frame, of: window, font: look.font, background: backgroundColor,
            colors: look.colors)
    }

    /// Where the cursor would be, on the screen.
    private func caretRect(_ location: Int) -> NSRect {
        firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
    }

    /// How far right the text goes in a line and the ones directly above and
    /// below, on the screen. A line that wraps fills the editor in all of its
    /// rows but the last, and only the line above has its last one here.
    private func endOfText(around line: NSRange) -> CGFloat {
        func end(_ line: NSRange) -> CGFloat {
            let end = caretRect(NSMaxRange(line))
            return abs(end.midY - caretRect(line.location).midY) < end.height / 2 ? end.maxX : .infinity
        }
        var farthest = end(line)
        if line.location > 0 {
            farthest = max(farthest, caretRect(NSMaxRange(lineOfText(at: line.location - 1))).maxX)
        }
        var next = 0
        (string as NSString).getLineStart(nil, end: &next, contentsEnd: nil, for: line)
        if next > NSMaxRange(line) { farthest = max(farthest, end(lineOfText(at: next))) }
        return farthest
    }

    func closeHint() { parameterHint.close() }
    private var isHintOpen: Bool { parameterHint.isOpen }

    // MARK: Brackets

    /// The brackets that were added to the text: by typing the opening one,
    /// by putting one around a selection, or by a completion. What is done
    /// with them is in `CodeBrackets.swift`.
    var added = CodePairs()

    // MARK: Running

    /// Command-Return, for an editor whose text can be run from it.
    var onRun: (() -> Void)?
    /// Escape and Command-Period, with nothing showing to send away.
    var onCancel: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if let onRun, window?.firstResponder === self, modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            closeCompletions()
            closeHint()
            onRun()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    // MARK: Marking

    /// What is wrong in the text, from whoever reports it.
    private(set) lazy var problems = CodeProblems(self)
    /// Has the language look for some.
    private(set) lazy var checking = CodeChecking(self)
    /// It goes up with every change to the text. A problem says which one it was found in.
    var version: Int { coloring.document.version }

    /// What `source` finds wrong with the text now, in place of what it
    /// found before: nothing takes its marks off. Those of other sources
    /// stay. When the text changes, those go that do not move with it, and one for a text that
    /// has changed already is not marked at all. The cursor and the
    /// selection stay where they are.
    func setProblems(_ found: [CodeProblem], from source: String) {
        problems.set(found, from: source)
    }

    /// Takes the flash off again; kept for tests to wait on.
    private(set) var flashing: Task<Void, Never>?

    /// Lights up what runs for half a second, or until the text changes.
    func flash(_ range: NSRange) {
        clearFlash()
        guard let layoutManager, NSMaxRange(range) <= string.utf16.count, range.length > 0 else { return }
        layoutManager.addTemporaryAttribute(
            .backgroundColor, value: NSColor.part(.accent, on: .center).withAlphaComponent(0.35), forCharacterRange: range)
        flashing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.clearFlash() }
        }
    }

    private func clearFlash() {
        guard flashing != nil else { return }
        flashing?.cancel()
        flashing = nil
        layoutManager?.removeTemporaryAttribute(
            .backgroundColor, forCharacterRange: NSRange(location: 0, length: string.utf16.count))
    }

    // MARK: Indentation

    /// Where the indentation is that the last Return wrote, until a change
    /// touches it. What closes a block takes one indent off there, and
    /// nowhere else. What is done with it is in `CodeIndentation.swift`.
    var indented: NSRange?

    /// Return starts the new line with the spaces and tabs of this one, up to
    /// the cursor when that is among them, and with one indent more after
    /// what opens a block.
    override func insertNewline(_ sender: Any?) {
        dismissed = nil
        guard selectedRange().location <= (string as NSString).length, !hasMarkedText() else { return super.insertNewline(sender) }
        finishClosingWord()
        if splitEmptyPair() { return }
        let cursor = selectedRange().location
        let text = string as NSString
        var end = text.lineRange(for: NSRange(location: cursor, length: 0)).location
        let start = end
        while end < cursor, [32, 9].contains(text.character(at: end)) { end += 1 }
        let more = opensBlock(before: cursor) ? indent.text : ""
        guard end > start || !more.isEmpty else { return super.insertNewline(sender) }
        let written = text.substring(with: NSRange(location: start, length: end - start)) + more
        // One change, undone by itself.
        breakUndoCoalescing()
        insertText("\n" + written, replacementRange: selectedRange())
        if selectedRange() == NSRange(location: cursor + 1 + written.utf16.count, length: 0) {
            indented = NSRange(location: cursor + 1, length: written.utf16.count)
        }
        breakUndoCoalescing()
    }

    /// Tab types a tab, or the spaces up to where one would end, by the
    /// language's setting. With lines selected it adds one indent to each.
    override func insertTab(_ sender: Any?) {
        guard !hasMarkedText(), selectedRanges.count == 1 else { return super.insertTab(sender) }
        let selected = selectedRange()
        let text = string as NSString
        guard NSMaxRange(selected) <= text.length else { return super.insertTab(sender) }
        if text.rangeOfCharacter(from: .newlines, range: selected).location != NSNotFound {
            closeCompletions()
            // It is not to open the list.
            keepsListClosed = true
            defer { keepsListClosed = false }
            return indentLines(in: selected)
        }
        // It cannot go on with a word, whichever it writes.
        finishClosingWord()
        let indent = indent
        guard indent.usesSpaces else { return super.insertTab(sender) }
        let cursor = selectedRange()
        insertText(indent.tab(atColumn: indent.column(of: cursor.location, in: string as NSString)), replacementRange: cursor)
    }

    /// Shift-Tab takes one indent off the cursor's line, or off each line
    /// with something selected.
    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        let text = string as NSString
        let selected = selectedRange()
        let indent = indent
        var ranges: [NSRange] = []
        var line = text.lineRange(for: NSRange(location: selected.location, length: 0))
        while true {
            let length = indent.firstIndent(of: line, in: text)
            if length > 0 { ranges.append(NSRange(location: line.location, length: length)) }
            let next = NSMaxRange(line)
            guard next < NSMaxRange(selected), next > line.location else { break }
            line = text.lineRange(for: NSRange(location: next, length: 0))
        }
        guard !ranges.isEmpty else { return }
        closeCompletions()
        // It is not to open the list.
        keepsListClosed = true
        defer { keepsListClosed = false }
        // One change, undone by itself.
        breakUndoCoalescing()
        guard remove(ranges) else { return }
        func moved(_ at: Int) -> Int {
            at - ranges.reduce(0) { $0 + max(0, min(at, NSMaxRange($1)) - $1.location) }
        }
        let start = moved(selected.location)
        setSelectedRange(NSRange(location: start, length: moved(NSMaxRange(selected)) - start))
        didChangeText()
        breakUndoCoalescing()
    }

    // MARK: Moving to the start of a line

    // Command-Left is one of these, and the Edit menu's item the other.
    override func moveToLeftEndOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLine(sender) }
    }

    override func moveToBeginningOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLine(sender) }
    }

    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLineAndModifySelection(sender) }
    }

    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLineAndModifySelection(sender) }
    }

    /// Stops at the first character after the indentation, or at the start of
    /// the line when it is there already. `move` goes to the start of the row,
    /// which is where it stays in the later rows of a line that wraps.
    private func moveToLineStart(_ move: () -> Void) {
        movingToLineStart = selectedRange()
        defer { movingToLineStart = nil }
        move()
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(stoppingAtText(ranges), affinity: affinity, stillSelecting: stillSelectingFlag)
        // The cursor went elsewhere.
        guard !isEditing else { return }
        closeCompletions()
        if !stillSelectingFlag { updateHint() }
    }

    /// Where a move to the start of a line goes instead. It is changed on its
    /// way, as a selection set after it would forget which end was moving.
    private func stoppingAtText(_ ranges: [NSValue]) -> [NSValue] {
        guard let old = movingToLineStart, ranges.count == 1, var new = ranges.first?.rangeValue, !hasMarkedText()
        else { return ranges }
        // From an empty last line, AppKit goes to the start of the one above.
        let line = lineOfText(at: old.location).location
        if new.location < line { new = NSRange(location: line, length: max(0, NSMaxRange(new) - line)) }
        guard let text = textStart(ofLineAt: new.location), old.location != text else { return [NSValue(range: new)] }
        if new.length == 0 { return [NSValue(range: NSRange(location: text, length: 0))] }
        // A selection made from inside the indentation has no text to stop at.
        guard NSMaxRange(new) > text else { return [NSValue(range: new)] }
        return [NSValue(range: NSRange(location: text, length: NSMaxRange(new) - text))]
    }

    /// Where the text begins in the line that starts at `start`. Nil when no
    /// line does, or it has no indentation, or nothing else.
    private func textStart(ofLineAt start: Int) -> Int? {
        let line = lineOfText(at: start)
        guard line.location == start else { return nil }
        let text = string as NSString
        var at = start
        while at < NSMaxRange(line), [32, 9].contains(text.character(at: at)) { at += 1 }
        return at > start && at < NSMaxRange(line) ? at : nil
    }

    // MARK: Deleting

    /// Takes out `ranges`, in order, as one change that is still to be told of
    /// with `didChangeText`. False when the text may not change.
    func remove(_ ranges: [NSRange]) -> Bool {
        guard shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: ranges.map { _ in "" })
        else { return false }
        textStorage?.beginEditing()
        for range in ranges.reversed() { textStorage?.replaceCharacters(in: range, with: "") }
        textStorage?.endEditing()
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        let selected = selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: selected.location - 1, length: 1)
        if !deleteWithClosing(range) { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        let selected = selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: selected.location, length: 1)
        if !deleteWithClosing(range) { super.deleteForward(sender) }
    }

    override func deleteToBeginningOfLine(_ sender: Any?) {
        if !deleteWholeLine() { super.deleteToBeginningOfLine(sender) }
    }

    /// Option-Delete stops at a dot or any other mark, so that a table goes
    /// and its schema stays. A mark goes by itself.
    override func deleteWordBackward(_ sender: Any?) {
        let selected = selectedRange()
        guard selected.length == 0, selected.location > 0, !hasMarkedText() else { return super.deleteWordBackward(sender) }
        let start = Self.wordStart(before: selected.location, in: string as NSString)
        let range = NSRange(location: start, length: selected.location - start)
        guard !deleteWithClosing(range), shouldChangeText(in: range, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: range, with: "")
        didChangeText()
    }

    /// Where what Option-Delete takes begins: the spaces before the cursor,
    /// and then a name or one mark. The start of a line is a stop too.
    private static func wordStart(before cursor: Int, in text: NSString) -> Int {
        var at = cursor
        func previous() -> NSRange { text.rangeOfComposedCharacterSequence(at: at - 1) }
        func isOne(_ range: NSRange, _ set: CharacterSet) -> Bool {
            text.substring(with: range).unicodeScalars.contains(where: set.contains)
        }
        while at > 0, isOne(previous(), .whitespaces) { at = previous().location }
        guard at > 0 else { return 0 }
        if isOne(previous(), .newlines) { return at < cursor ? at : previous().location }
        let name = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard isOne(previous(), name) else { return previous().location }
        while at > 0, isOne(previous(), name) { at = previous().location }
        return at
    }

}

/// Lets clicks through to the editor it is on.
private final class PlaceholderLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}
