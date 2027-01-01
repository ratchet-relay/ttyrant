import AppKit
import TTYrantKit

/// Colors the text of an editor, only where its tokens changed. The colors
/// are temporary attributes of the layout manager: AppKit does not lay the
/// text out again for those, as it does for any in the text itself. In a long
/// text only the lines near those in sight have them: AppKit keeps all of them
/// in one list, and putting one in a list of a whole script's takes a millisecond.
@MainActor
final class CodeColoring: NSObject, @preconcurrency NSTextStorageDelegate {
    /// How long reading may hold up a key.
    private static let budget = Duration.milliseconds(4)

    private weak var view: NSTextView?
    /// Follows every change to the text, whoever makes it.
    let document: CodeDocument
    /// The lines colored last; for tests.
    private(set) var colored = IndexSet()
    private var isWaiting = false
    /// Characters of the text are about to be others, whoever changes them.
    var onCharactersChange: (() -> Void)?
    /// These ranges were colored again, and have nothing drawn over them
    /// but their colors and styles. The marks of problems are lines as well,
    /// and whoever draws them puts them back.
    var onColored: (([NSRange]) -> Void)?

    /// Without them the text stays plain.
    var colors: EditorColors? {
        didSet {
            guard colors != oldValue else { return }
            document.drawAgain()
            colorNearby()
        }
    }

    init(_ view: NSTextView) {
        self.view = view
        document = CodeDocument(view.string)
        super.init()
        // Asking for it puts the view on the older layout, the one with
        // temporary attributes.
        _ = view.layoutManager
        view.textStorage?.delegate = self
    }

    // MARK: The text's own attributes

    /// What all of the text has, under the colors.
    private var base: [NSAttributedString.Key: NSObject] = [:]

    /// Gives all of the text these, and what is typed from now on.
    func setBase(_ attributes: [NSAttributedString.Key: NSObject]) {
        base = attributes
        guard let view, let storage = view.textStorage else { return }
        view.typingAttributes.merge(attributes) { $1 }
        storage.beginEditing()
        applyBase(to: NSRange(location: 0, length: storage.length), of: storage)
        storage.endEditing()
    }

    /// Only where it is not so already, as any change is laid out again.
    private func applyBase(to range: NSRange, of storage: NSTextStorage) {
        for (key, value) in base {
            var others: [NSRange] = []
            storage.enumerateAttribute(key, in: range) { found, part, _ in
                if !value.isEqual(found) { others.append(part) }
            }
            for part in others { storage.addAttribute(key, value: value, range: part) }
        }
    }

    // Before AppKit gives characters the font lacks one of their own, which
    // is to stay.
    func textStorage(
        _ storage: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength change: Int
    ) {
        guard mask.contains(.editedCharacters) else { return }
        onCharactersChange?()
        document.edit(
            NSRange(location: range.location, length: range.length - change), with: storage.mutableString.substring(with: range))
        // Undoing brings back the text of an older theme.
        applyBase(to: range, of: storage)
    }

    // MARK: Colors

    /// Colors what changed since the last time. What takes too long to read
    /// follows by itself, in parts, with keys in between.
    func update() {
        _ = document.update(within: Self.budget)
        colorNearby()
        guard !document.isUpToDate, !isWaiting else { return }
        isWaiting = true
        DispatchQueue.main.async { [weak self] in
            self?.isWaiting = false
            self?.update()
        }
    }

    /// The most lines that are colored whether they are in sight or not.
    private static let fewLines = 1000
    /// How many lines above and below those in sight are colored too.
    private static let linesAround = 100

    /// What is in sight, with what AppKit drew around it ahead of scrolling:
    /// that is drawn again only when its colors are others.
    private func drawnRect(of view: NSTextView) -> NSRect {
        let (visible, prepared) = (view.visibleRect, view.preparedContentRect)
        return visible.intersects(prepared) ? visible.union(prepared) : visible
    }

    /// Colors what is about to be drawn, or was drawn ahead.
    func colorBeforeDrawing() {
        guard let view else { return }
        color(in: drawnRect(of: view))
    }

    /// Colors what is to be colored in and around `rect`, which is about to be drawn.
    func color(in rect: NSRect) {
        guard document.count > Self.fewLines, let view, let layout = view.layoutManager, let container = view.textContainer else {
            return colorNearby()
        }
        let origin = view.textContainerOrigin
        color(around: layout.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container))
    }

    /// The same for what is drawn, without having it laid out. What the
    /// last edit moved into sight is colored before it is drawn.
    private func colorNearby() {
        guard document.count > Self.fewLines, let view, let layout = view.layoutManager, let container = view.textContainer else {
            return color(document.takeUndrawn(in: 0...(document.count - 1)))
        }
        let (rect, origin) = (drawnRect(of: view), view.textContainerOrigin)
        color(around: layout.glyphRange(
            forBoundingRectWithoutAdditionalLayout: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container))
    }

    private func color(around glyphs: NSRange) {
        guard let layout = view?.layoutManager else { return }
        let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let (first, last) = (document.line(at: range.location), document.line(at: NSMaxRange(range)))
        color(document.takeUndrawn(in: max(first - Self.linesAround, 0)...(last + Self.linesAround)))
    }

    private func color(_ lines: IndexSet) {
        colored = lines
        guard let colors, let layout = view?.layoutManager else { return }
        var ranges: [NSRange] = []
        for part in lines.rangeView {
            let start = document.range(of: part.lowerBound).location
            let whole = NSRange(location: start, length: NSMaxRange(document.range(of: part.upperBound - 1)) - start)
            guard whole.length > 0 else { continue }
            ranges.append(whole)
            for key in CodeStyle.paintedKeys { layout.removeTemporaryAttribute(key, forCharacterRange: whole) }
            for line in part {
                let start = document.range(of: line).location
                for token in document.tokens(of: line) {
                    let range = NSRange(location: start + token.range.location, length: token.range.length)
                    let color = colors.color(token.kind)
                    layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
                    if let style = colors.styles[token.kind] {
                        layout.addTemporaryAttributes(style.painted(in: color), forCharacterRange: range)
                    }
                }
            }
        }
        if !ranges.isEmpty { onColored?(ranges) }
    }

    /// Underlines the kinds of code that have one once more, after every
    /// underline was taken off the text, those of problems among them. Only a
    /// theme that underlines a kind has anything to read here.
    func underlineAgain() {
        guard let colors, let view, let layout = view.layoutManager else { return }
        let kinds = Set(colors.styles.filter { $0.value.contains(.underline) }.keys)
        guard !kinds.isEmpty else { return }
        let length = view.string.utf16.count
        for line in 0..<document.count where document.isDrawn(line) {
            let whole = document.range(of: line)
            // A line not read again yet has the tokens of what it was.
            for token in document.tokens(of: line) where kinds.contains(token.kind) {
                let range = NSIntersectionRange(
                    NSRange(location: whole.location + token.range.location, length: token.range.length),
                    NSIntersectionRange(whole, NSRange(location: 0, length: length)))
                if range.length > 0 {
                    layout.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: range)
                }
            }
        }
    }
}
