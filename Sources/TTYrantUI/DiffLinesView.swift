import AppKit
import SwiftUI
import TTYrantKit

/// Lines of a diff that follow one another, as a review shows them. Only the
/// ones near the screen have a view, and a view that scrolls away is used
/// again for a line that scrolls in: SwiftUI takes about a millisecond to make
/// each row and lays the whole review out for it, which shows in scrolling.
struct DiffLines: NSViewRepresentable {
    /// What is drawn. The same one again draws nothing.
    struct Content: Equatable {
        /// Every line of the file, and which of them are here.
        var lines: [GitDiff.Line]
        var range: Range<Int>
        /// Where each line of the file starts, as `DiffHeights` has it.
        var tops: [CGFloat]
        var numberWidth: CGFloat
        var tokens: [Int: [CodeToken]]
        var font: NSFont
        var colors: DiffLineColors
        /// What Find looks for, and the line of the match it is at.
        var found: SearchQuery?
        var current: Int?
        /// The line a new comment is being written on. Another begun there would throw it away.
        var drafting: Int?

        func takesComment(_ index: Int) -> Bool { lines[index].kind != .hunk && lines[index].id != drafting }
        func top(_ index: Int) -> CGFloat { tops[index] - tops[range.lowerBound] }
        func height(_ index: Int) -> CGFloat { tops[index + 1] - tops[index] }
        /// The line at a height, or the nearest.
        func index(at y: CGFloat) -> Int {
            var (low, high) = (range.lowerBound, range.upperBound - 1)
            while low < high {
                let middle = (low + high + 1) / 2
                if top(middle) <= y { low = middle } else { high = middle - 1 }
            }
            return low
        }
    }

    let key: String
    let content: Content
    let model: ReviewModel
    /// Opens a box to comment on a line.
    let comment: (GitDiff.Line) -> Void
    /// Gives the review the keys.
    let focus: () -> Void

    func makeNSView(context: Context) -> DiffLinesView { DiffLinesView() }

    func updateNSView(_ view: DiffLinesView, context: Context) {
        view.key = key
        view.model = model
        view.comment = comment
        view.focus = focus
        view.content = content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DiffLinesView, context: Context) -> CGSize? {
        CGSize(width: proposal.replacingUnspecifiedDimensions().width, height: content.top(content.range.upperBound))
    }
}

/// The colors a review draws code with.
struct DiffLineColors: Equatable {
    var text: NSColor
    var context: NSColor
    var faint: NSColor
    var added: NSColor
    var deleted: NSColor
    var hunk: NSColor
    var accent: NSColor
    var overAccent: NSColor
    var code: CodeColors

    /// Asked for as SwiftUI draws, so that it draws again when they change.
    @MainActor init(code: CodeColors, on surface: ThemeSurface = .center) {
        text = .part(.text, on: surface)
        context = .part(.secondaryText, on: surface)
        faint = .part(.faintText, on: surface)
        added = .part(.added, on: surface)
        deleted = .part(.deleted, on: surface)
        hunk = .part(.hunk, on: surface)
        accent = .part(.accent, on: surface)
        overAccent = .over(.accent, on: surface)
        self.code = code
    }
}

final class DiffLinesView: NSView {
    /// How far from the screen a line has a view.
    private static let margin: CGFloat = 300

    var key = ""
    weak var model: ReviewModel?
    var comment: (GitDiff.Line) -> Void = { _ in }
    var focus: () -> Void = {}
    var content: DiffLines.Content? {
        didSet {
            guard content != oldValue else { return }
            if content?.lines != oldValue?.lines || content?.range != oldValue?.range { selection = nil }
            hovered = nil
            for (index, row) in rows where content?.range.contains(index) != true { drop(row, at: index) }
            for (index, row) in rows { fill(row, at: index) }
            showRows()
        }
    }
    /// The lines that have a view, by index in the file.
    private(set) var rows: [Int: DiffRowView] = [:]
    private var spare: [DiffRowView] = []
    private weak var watched: NSClipView?
    private weak var host: NSView?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        // It follows what shows by itself.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    // MARK: Rows

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watch()
        showRows()
    }

    override func setFrameSize(_ size: NSSize) {
        let isWider = size.width != frame.width
        super.setFrameSize(size)
        if isWider { for (index, row) in rows { place(row, at: index) } }
        showRows()
    }

    override func setFrameOrigin(_ origin: NSPoint) {
        super.setFrameOrigin(origin)
        showRows()
    }

    /// SwiftUI puts it in a view of its own and moves that one, as when a file
    /// above is folded: neither this view nor the clip view hears of it.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        let center = NotificationCenter.default
        if let host { center.removeObserver(self, name: NSView.frameDidChangeNotification, object: host) }
        host = superview
        guard let host else { return }
        host.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(scrolled), name: NSView.frameDidChangeNotification, object: host)
    }

    private func watch() {
        let clip = window == nil ? nil : enclosingScrollView?.contentView
        guard clip !== watched else { return }
        let center = NotificationCenter.default
        if let watched {
            center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: watched)
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: watched)
        }
        watched = clip
        guard let clip else { return }
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(scrolled), name: NSView.frameDidChangeNotification, object: clip)
    }

    @objc private func scrolled() {
        showRows()
        // The lines move under a pointer that stands still.
        if let hovered, let window { hover(at: convert(window.mouseLocationOutsideOfEventStream, from: nil), from: hovered) }
    }

    private func showRows() {
        // SwiftUI can put it in its scroll view after it is in the window.
        if watched == nil { watch() }
        var near: Range<Int>?
        if let content, !content.range.isEmpty, let watched {
            let screen = convert(watched.bounds, from: watched).insetBy(dx: 0, dy: -Self.margin)
            if screen.maxY > 0, screen.minY < content.top(content.range.upperBound) {
                near = content.index(at: screen.minY)..<content.index(at: screen.maxY) + 1
            }
        }
        for (index, row) in rows where near?.contains(index) != true { drop(row, at: index) }
        guard let near else {
            // A file far from the screen keeps none.
            spare.forEach { $0.removeFromSuperview() }
            spare = []
            return
        }
        for index in near where rows[index] == nil {
            let row = spare.popLast() ?? DiffRowView()
            if row.superview == nil { addSubview(row, positioned: .below, relativeTo: addButton) }
            rows[index] = row
            fill(row, at: index)
            row.isHidden = false
        }
    }

    private func drop(_ row: DiffRowView, at index: Int) {
        rows[index] = nil
        row.isHidden = true
        spare.append(row)
    }

    private func place(_ row: DiffRowView, at index: Int) {
        guard let content else { return }
        row.frame = NSRect(x: 0, y: content.top(index), width: bounds.width, height: content.height(index))
    }

    private func fill(_ row: DiffRowView, at index: Int) {
        guard let content else { return }
        place(row, at: index)
        let line = content.lines[index]
        row.show(
            .init(
                line: line, tokens: content.tokens[line.id] ?? [], numberWidth: content.numberWidth, font: content.font, colors: content.colors,
                found: content.found, isCurrent: content.current == line.id))
        row.selected = selected(in: index)
        row.comment = content.takesComment(index) ? { [weak self] in self?.comment(line) } : nil
    }

    // MARK: Commenting

    private var hovered: Int? {
        didSet {
            guard hovered != oldValue else { return }
            guard let hovered, let content, content.takesComment(hovered) else { return addButton.isHidden = true }
            addButton.image = Self.plus(content.colors)
            addButton.frame = NSRect(x: 2, y: content.top(hovered) + (content.height(hovered) - 15) / 2, width: 15, height: 15)
            addButton.isHidden = false
        }
    }

    private lazy var addButton: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(addComment))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = "Comment on this line"
        button.setAccessibilityLabel("Comment on this line")
        button.isHidden = true
        addSubview(button)
        return button
    }()

    private static func plus(_ colors: DiffLineColors) -> NSImage {
        let icon = Icon.addBold.image(size: 12, color: colors.overAccent)
        return NSImage(size: NSSize(width: 15, height: 15), flipped: false) { rect in
            colors.accent.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            icon.draw(in: rect.insetBy(dx: 1.5, dy: 1.5))
            return true
        }
    }

    @objc private func addComment() {
        guard let hovered, let content else { return }
        comment(content.lines[hovered])
        self.hovered = nil
    }

    override func mouseEntered(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil), from: nil) }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hover(at: point, from: hovered)
        showCursor(at: point)
    }
    override func mouseExited(with event: NSEvent) { hovered = nil }

    private func hover(at point: NSPoint, from old: Int?) {
        guard let content, !content.range.isEmpty, bounds.contains(point) else { return hovered = nil }
        let index = content.index(at: point.y)
        if index != old { hovered = index }
    }

    /// The cursor rects are not enough: with them alone the arrow shows over the button.
    override func cursorUpdate(with event: NSEvent) { showCursor(at: convert(event.locationInWindow, from: nil)) }

    private func showCursor(at point: NSPoint) {
        guard visibleRect.contains(point) else { return }
        let cursor = cursor(at: point)
        if NSCursor.current != cursor { cursor.set() }
    }

    func cursor(at point: NSPoint) -> NSCursor {
        !addButton.isHidden && addButton.frame.contains(point) ? .pointingHand : .iBeam
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .iBeam)
        if !addButton.isHidden { addCursorRect(addButton.frame, cursor: .pointingHand) }
    }

    // MARK: Selecting

    /// A place in the text: a line by index, and how far into it in UTF-16.
    struct Spot: Comparable {
        var line: Int
        var offset: Int
        static func < (a: Spot, b: Spot) -> Bool { (a.line, a.offset) < (b.line, b.offset) }
    }
    /// Where the selection was begun and where it is dragged to.
    private(set) var selection: (from: Spot, to: Spot)? {
        didSet { for (index, row) in rows { row.selected = selected(in: index) } }
    }

    private func selected(in index: Int) -> NSRange? {
        guard let content, let selection else { return nil }
        let (start, end) = (min(selection.from, selection.to), max(selection.from, selection.to))
        guard start < end, start.line <= index, index <= end.line else { return nil }
        let from = index == start.line ? start.offset : 0
        let to = index == end.line ? end.offset : content.lines[index].text.utf16.count
        return NSRange(location: from, length: max(to - from, 0))
    }

    /// The text selected, its lines without their numbers and signs.
    var selectedText: String? {
        guard let content, let selection, selection.from != selection.to else { return nil }
        let lines = min(selection.from, selection.to).line...max(selection.from, selection.to).line
        return lines.map { index in selected(in: index).map { (content.lines[index].text as NSString).substring(with: $0) } ?? "" }.joined(separator: "\n")
    }

    func clearSelection() { selection = nil }

    /// The gap between characters nearest to a point, or the character under it.
    private func spot(at point: NSPoint, isCharacter: Bool = false) -> Spot? {
        guard let content, !content.range.isEmpty else { return nil }
        if point.y < 0 { return Spot(line: content.range.lowerBound, offset: 0) }
        let index = content.index(at: point.y)
        let length = content.lines[index].text.utf16.count
        if point.y >= content.top(content.range.upperBound) { return Spot(line: index, offset: length) }
        guard let row = rows[index] else { return Spot(line: index, offset: 0) }
        let offset = isCharacter ? row.character(at: convert(point, to: row)) : row.offset(at: convert(point, to: row))
        return Spot(line: index, offset: min(offset, length))
    }

    private func select(_ from: Spot, _ to: Spot) {
        if model?.selecting !== self { model?.selecting?.clearSelection() }
        model?.selecting = self
        selection = (from, to)
    }

    /// What a selection grows by: one click begins it by characters, two by words, three by lines.
    private enum Unit { case character, word, line }
    /// What the clicks selected, which a drag grows from and never cuts into.
    private var start: (from: Spot, to: Spot, unit: Unit)?

    private func range(at point: NSPoint, by unit: Unit) -> (from: Spot, to: Spot)? {
        guard let content, let spot = spot(at: point, isCharacter: unit == .word) else { return nil }
        let text = content.lines[spot.line].text
        switch unit {
        case .character: return (spot, spot)
        case .word:
            guard !text.isEmpty else { return (spot, spot) }
            let word = NSAttributedString(string: text).doubleClick(at: min(spot.offset, text.utf16.count - 1))
            return (Spot(line: spot.line, offset: word.location), Spot(line: spot.line, offset: NSMaxRange(word)))
        case .line: return (Spot(line: spot.line, offset: 0), Spot(line: spot.line, offset: text.utf16.count))
        }
    }

    override func mouseDown(with event: NSEvent) {
        focus()
        let point = convert(event.locationInWindow, from: nil)
        let unit: Unit = event.clickCount == 1 ? .character : event.clickCount == 2 ? .word : .line
        guard let range = range(at: point, by: unit) else { return }
        if unit == .character, event.modifierFlags.contains(.shift), let selection {
            start = (selection.from, selection.from, unit)
            select(selection.from, range.to)
        } else {
            start = (range.from, range.to, unit)
            select(range.from, range.to)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        autoscroll(with: event)
        guard selection != nil, let start, let range = range(at: convert(event.locationInWindow, from: nil), by: start.unit) else { return }
        if range.from < start.from { select(start.to, range.from) } else { select(start.from, max(start.to, range.to)) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let spot = spot(at: point, isCharacter: true), let word = range(at: point, by: .word) else { return nil }
        let isIn = selected(in: spot.line).map { NSLocationInRange(spot.offset, $0) } ?? false
        if !isIn { select(word.from, word.to) }
        guard selectedText != nil else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copySelection), keyEquivalent: "").target = self
        return menu
    }

    @objc func copySelection() {
        guard let selectedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedText, forType: .string)
    }
}

/// One line of a diff, drawn as `DiffLineRow` draws it.
final class DiffRowView: NSView, @preconcurrency NSLayoutManagerDelegate {
    struct Content: Equatable {
        var line: GitDiff.Line
        var tokens: [CodeToken]
        var numberWidth: CGFloat
        var font: NSFont
        var colors: DiffLineColors
        var found: SearchQuery?
        var isCurrent: Bool
    }

    private var content: Content?
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer()
    /// How far apart the text's lines are, once it is known how many there are.
    /// SwiftUI, which the row's height is from, has them closer than TextKit
    /// does, and other fonts do not move them.
    private(set) var pitch: CGFloat?
    private(set) var lineCount = 0
    var comment: (() -> Void)?
    var selected: NSRange? {
        didSet { if selected != oldValue { needsDisplay = true } }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.delegate = self
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    /// The clicks are for the lines together.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ size: NSSize) {
        guard size != frame.size else { return }
        super.setFrameSize(size)
        fit()
    }

    func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        storage.setAttributedString(Self.text(content))
        fit()
    }

    /// Where the line's text goes.
    private var textRect: NSRect {
        guard let content else { return .zero }
        switch content.line.kind {
        case .hunk: return bounds.insetBy(dx: 10, dy: 4)
        case .note: return bounds.insetBy(dx: DiffLineRow.notePadding, dy: 3)
        case .context, .added, .deleted:
            let left = DiffLineRow.leading + content.numberWidth * 2 + DiffLineRow.signWidth
            return NSRect(x: left, y: 1, width: max(bounds.width - left - DiffLineRow.trailing, 1), height: max(bounds.height - 2, 0))
        }
    }

    private func fit() {
        needsDisplay = true
        guard let content else { return }
        let isHunk = content.line.kind == .hunk
        container.maximumNumberOfLines = isHunk ? 1 : 0
        container.lineBreakMode = isHunk ? .byTruncatingTail : .byWordWrapping
        container.size = NSSize(width: max(textRect.width, 1), height: .greatestFiniteMagnitude)
        pitch = nil
        relayout()
        lineCount = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, _, _ in self.lineCount += 1 }
        guard lineCount > 0, textRect.height > 0 else { return }
        pitch = textRect.height / CGFloat(lineCount)
        relayout()
    }

    private func relayout() {
        layout.invalidateLayout(forCharacterRange: NSRange(location: 0, length: storage.length), actualCharacterRange: nil)
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>, lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>, in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard let pitch, let font = content?.font else { return false }
        rect.pointee.size.height = pitch
        used.pointee.size.height = pitch
        baselineOffset.pointee = layoutManager.defaultBaselineOffset(for: font)
        return true
    }

    private static func text(_ content: Content) -> NSAttributedString {
        let (line, colors) = (content.line, content.colors)
        let color: NSColor =
            switch line.kind {
            case .hunk: colors.hunk
            case .note: colors.faint
            case .context: colors.context
            case .added, .deleted: colors.text
            }
        let font = line.kind == .note ? NSFontManager.shared.convert(content.font, toHaveTrait: .italicFontMask) : content.font
        let text = NSMutableAttributedString(string: line.text, attributes: [.font: font, .foregroundColor: color])
        let whole = NSRange(location: 0, length: text.length)
        for token in content.tokens {
            let range = NSIntersectionRange(token.range, whole)
            guard range.length > 0 else { continue }
            text.addAttribute(.foregroundColor, value: NSColor(colors.code.color(token.kind)), range: range)
            guard let style = colors.code.styles[token.kind] else { continue }
            text.addAttributes(style.lines, range: range)
            // The height of a wrapped line is worked out from the plain font's letters.
            let styled = style.font(from: font)
            if styled.maximumAdvancement.width == font.maximumAdvancement.width { text.addAttribute(.font, value: styled, range: range) }
        }
        if let found = content.found, line.kind != .hunk, line.kind != .note {
            for range in found.ranges(in: line.text) {
                text.addAttributes(
                    [.backgroundColor: content.isCurrent ? NSColor.systemOrange : .findHighlightColor, .foregroundColor: NSColor.black],
                    range: NSRange(range, in: line.text))
            }
        }
        return text
    }

    /// The character under a point, or the nearest, in UTF-16.
    func character(at point: NSPoint) -> Int {
        guard storage.length > 0 else { return 0 }
        let origin = textRect.origin
        return layout.characterIndex(
            for: NSPoint(x: point.x - origin.x, y: point.y - origin.y), in: container, fractionOfDistanceBetweenInsertionPoints: nil)
    }

    /// How far into the text the gap between characters nearest to a point is, in UTF-16.
    func offset(at point: NSPoint) -> Int {
        guard storage.length > 0 else { return 0 }
        let origin = textRect.origin
        var part: CGFloat = 0
        let index = layout.characterIndex(
            for: NSPoint(x: point.x - origin.x, y: point.y - origin.y), in: container, fractionOfDistanceBetweenInsertionPoints: &part)
        guard part > 0.5, index < storage.length else { return index }
        // Past the whole of a character made of several.
        return NSMaxRange((storage.string as NSString).rangeOfComposedCharacterSequence(at: index))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let (line, colors) = (content.line, content.colors)
        let tint: NSColor? =
            switch line.kind {
            case .added: colors.added
            case .deleted: colors.deleted
            default: nil
            }
        if let fill = line.kind == .hunk ? colors.hunk.fainter(0.10) : tint?.fainter(0.14) {
            fill.setFill()
            bounds.fill(using: .sourceOver)
        }
        let origin = textRect.origin
        let glyphs = layout.glyphRange(for: container)
        if let selected {
            NSColor.selectedTextBackgroundColor.setFill()
            if storage.length == 0 {
                NSRect(x: origin.x, y: 0, width: 4, height: bounds.height).fill()
            } else {
                layout.enumerateEnclosingRects(
                    forGlyphRange: layout.glyphRange(forCharacterRange: selected, actualCharacterRange: nil),
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
                ) { rect, _ in rect.offsetBy(dx: origin.x, dy: origin.y).fill() }
            }
        }
        layout.drawBackground(forGlyphRange: glyphs, at: origin)
        layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
        guard line.kind != .hunk, line.kind != .note else { return }
        // On the baseline of the code's first line, which other fonts can lower.
        let baseline = origin.y + (glyphs.length > 0 ? layout.location(forGlyphAt: 0).y : layout.defaultBaselineOffset(for: content.font))
        func draw(_ text: String, _ color: NSColor, x: CGFloat, width: CGFloat, isCentered: Bool = false) {
            let text = NSAttributedString(string: text, attributes: [.font: content.font, .foregroundColor: color])
            let room = width - text.size().width
            text.draw(at: NSPoint(x: x + (isCentered ? room / 2 : room), y: baseline - layout.defaultBaselineOffset(for: content.font)))
        }
        let left = DiffLineRow.leading
        if let old = line.old { draw(String(old), colors.faint, x: left, width: content.numberWidth) }
        if let new = line.new { draw(String(new), colors.faint, x: left + content.numberWidth, width: content.numberWidth) }
        if let tint {
            draw(line.kind == .added ? "+" : "−", tint, x: left + content.numberWidth * 2, width: DiffLineRow.signWidth, isCentered: true)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: VoiceOver

    override func accessibilityLabel() -> String? {
        guard let line = content?.line else { return nil }
        return switch line.kind {
        case .hunk, .note: nil
        case .added: "Added, line \(line.new ?? 0)"
        case .deleted: "Deleted, line \(line.old ?? 0)"
        case .context: "Line \(line.new ?? 0)"
        }
    }

    override func accessibilityValue() -> Any? { content?.line.text }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let comment else { return nil }
        return [
            NSAccessibilityCustomAction(name: "Comment on this line") {
                comment()
                return true
            }
        ]
    }
}

private extension NSColor {
    /// As SwiftUI's `opacity`: of what it has.
    func fainter(_ part: CGFloat) -> NSColor { withAlphaComponent(alphaComponent * part) }
}
