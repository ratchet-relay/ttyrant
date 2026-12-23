import AppKit
import SwiftTerm

/// The terminal's own find bar, for the tabs that are not terminals, so that
/// Find looks and works the same in all of them.
public final class FindBarView: NSView, TerminalFindBarDelegate {
    /// How the text is to be found: the bar's three checkboxes.
    public struct Options: Equatable, Sendable {
        public var caseSensitive = false
        public var regex = false
        public var wholeWord = false

        public init() {}
    }

    /// The text or an option changed.
    public var onChange: ((String, Options) -> Void)?
    /// The next match is asked for (true), or the one before.
    public var onStep: ((Bool) -> Void)?
    public var onClose: (() -> Void)?

    private let bar: any TerminalFindBar
    private var isFocusDue = false

    public init(options: Options) {
        bar = TerminalView.ttyrantFindBar(
            options: SearchOptions(caseSensitive: options.caseSensitive, regex: options.regex, wholeWord: options.wholeWord))
        super.init(frame: .zero)
        bar.findBarDelegate = self
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    public var text: String {
        get { bar.searchText }
        set { if bar.searchText != newValue { bar.searchText = newValue } }
    }

    /// Gives the field the keyboard, once the bar is in a window.
    public func focus() {
        isFocusDue = window == nil
        if !isFocusDue { bar.focusSearchField() }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, isFocusDue { focus() }
    }

    public func findBarSearchTextChanged(_ bar: any TerminalFindBar) { changed() }
    public func findBarOptionsChanged(_ bar: any TerminalFindBar) { changed() }
    public func findBar(_ bar: any TerminalFindBar, findNext forward: Bool) { onStep?(forward) }
    public func findBarClose(_ bar: any TerminalFindBar) { onClose?() }

    private func changed() {
        var options = Options()
        options.caseSensitive = bar.options.caseSensitive
        options.regex = bar.options.regex
        options.wholeWord = bar.options.wholeWord
        onChange?(bar.searchText, options)
    }
}
