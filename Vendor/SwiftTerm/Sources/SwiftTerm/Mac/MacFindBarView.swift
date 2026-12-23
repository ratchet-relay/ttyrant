//
//  MacFindBarView.swift
//  SwiftTerm
//

#if !SWIFTTERM_EMBEDDED
#if os(macOS)
import AppKit

/// The built-in find bar. Applications replace it with ``TerminalView/findBarProvider``.
final class TerminalFindBarView: NSVisualEffectView, NSSearchFieldDelegate, TerminalFindBar {
    weak var findBarDelegate: TerminalFindBarDelegate?

    private let searchField = NSSearchField()
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()
    private let caseSensitiveButton = NSButton(checkboxWithTitle: "Aa", target: nil, action: nil)
    private let regexButton = NSButton(checkboxWithTitle: ".*", target: nil, action: nil)
    private let wholeWordButton = NSButton(checkboxWithTitle: "Word", target: nil, action: nil)

    var searchText: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue }
    }

    var options: SearchOptions {
        get {
            SearchOptions(
                caseSensitive: caseSensitiveButton.state == .on,
                regex: regexButton.state == .on,
                wholeWord: wholeWordButton.state == .on
            )
        }
        // TTYrant: a bar can be made with options chosen before.
        set {
            caseSensitiveButton.state = newValue.caseSensitive ? .on : .off
            regexButton.state = newValue.regex ? .on : .off
            wholeWordButton.state = newValue.wholeWord ? .on : .off
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    func focusSearchField() {
        window?.makeFirstResponder(searchField)
    }

    /// Shows the arrow over the bar's controls, whose cursor updates travel up
    /// the responder chain and would otherwise reach the terminal view and its
    /// I-beam. The search field keeps the I-beam it sets for its own text.
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    private func setup() {
        wantsLayer = true
        material = .popover
        blendingMode = .withinWindow
        state = .active
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        searchField.placeholderString = "Find"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchFieldAction)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configureButton(previousButton, symbol: "chevron.up", tooltip: "Previous")
        previousButton.target = self
        previousButton.action = #selector(previousTapped)

        configureButton(nextButton, symbol: "chevron.down", tooltip: "Next")
        nextButton.target = self
        nextButton.action = #selector(nextTapped)

        configureButton(closeButton, symbol: "xmark", tooltip: "Close")
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        configureOptionButton(caseSensitiveButton, tooltip: "Case Sensitive")
        configureOptionButton(regexButton, tooltip: "Regex")
        configureOptionButton(wholeWordButton, tooltip: "Whole Word")

        let stack = NSStackView(views: [
            searchField,
            previousButton,
            nextButton,
            caseSensitiveButton,
            regexButton,
            wholeWordButton,
            closeButton
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            widthAnchor.constraint(lessThanOrEqualToConstant: 520)
        ])
    }

    private func configureButton(_ button: NSButton, symbol: String, tooltip: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .texturedRounded
        button.setButtonType(.momentaryPushIn)
        button.controlSize = .small
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.toolTip = tooltip
    }

    private func configureOptionButton(_ button: NSButton, tooltip: String) {
        button.setButtonType(.switch)
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11)
        button.toolTip = tooltip
        button.target = self
        button.action = #selector(optionChanged)
    }

    @objc private func searchFieldAction() {
        let backward = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        findBarDelegate?.findBar(self, findNext: !backward)
    }

    // TTYrant: the field sends its action by itself a moment after typing
    // stops, even once the bar is closed. Here that is no step to the next
    // match, as Return is, but only word of the text, which its clear button
    // changes too.
    fileprivate func ttyrantOnlyReportsText() {
        searchField.action = #selector(ttyrantFieldAction)
    }

    @objc private func ttyrantFieldAction() {
        findBarDelegate?.findBarSearchTextChanged(self)
    }

    @objc private func previousTapped() {
        findBarDelegate?.findBar(self, findNext: false)
    }

    @objc private func nextTapped() {
        findBarDelegate?.findBar(self, findNext: true)
    }

    @objc private func closeTapped() {
        findBarDelegate?.findBarClose(self)
    }

    @objc private func optionChanged() {
        findBarDelegate?.findBarOptionsChanged(self)
    }

    func controlTextDidChange(_ obj: Notification) {
        findBarDelegate?.findBarSearchTextChanged(self)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            findBarDelegate?.findBarClose(self)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            searchFieldAction()
            return true
        }
        return false
    }
}

// TTYrant: the built-in bar for views that are not terminals.
extension TerminalView {
    public static func ttyrantFindBar(options: SearchOptions) -> any TerminalFindBar {
        let bar = TerminalFindBarView()
        bar.options = options
        bar.ttyrantOnlyReportsText()
        return bar
    }
}
#endif

#endif // !SWIFTTERM_EMBEDDED
