import AppKit

/// The numbers of an editor's lines, in a strip at its left. A text with
/// nothing in it has line 1.
final class LineNumbers: NSRulerView {
    private static let padding: CGFloat = 6

    private weak var editor: NSTextView?
    var fill = NSColor.clear { didSet { needsDisplay = true } }
    var color = NSColor.textColor { didSet { needsDisplay = true } }
    private var font: NSFont { editor?.font ?? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) }
    /// The lines whose number is in a color of its own, as one with an error is.
    var marks: [Int: NSColor] = [:] {
        didSet { if marks != oldValue { needsDisplay = true } }
    }
    /// Where each line starts, in UTF-16 units.
    private var starts = [0]

    /// Puts them beside `editor`, which is in `scroll`.
    init(for editor: NSTextView, in scroll: NSScrollView) {
        self.editor = editor
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = editor
        // The rows are the older layout's: the editor is on it from the start,
        // rather than changing over once the numbers are first drawn.
        _ = editor.layoutManager
        // A ruler draws over the text otherwise.
        clipsToBounds = true
        scroll.verticalRulerView = self
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        editor.postsFrameChangedNotifications = true
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(moved), name: NSView.frameDidChangeNotification, object: editor)
        center.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(moved), name: NSTextView.didChangeSelectionNotification, object: editor)
        textChanged()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// To be called when the text or its font is another.
    func textChanged() {
        let text = (editor?.string ?? "") as NSString
        var units = [unichar](repeating: 0, count: text.length)
        text.getCharacters(&units, range: NSRange(location: 0, length: text.length))
        starts = [0]
        for (index, unit) in units.enumerated() {
            switch unit {
            case 10, 0x85, 0x2028, 0x2029: starts.append(index + 1)
            case 13 where index + 1 == units.count || units[index + 1] != 10: starts.append(index + 1)
            default: break
            }
        }
        // As wide as the last number.
        let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
        let width = (CGFloat(String(starts.count).count) * digit + Self.padding * 2).rounded(.up)
        if ruleThickness != width { ruleThickness = width }
        makeRoom()
        needsDisplay = true
    }

    /// How far the text has been moved for it.
    private var room: CGFloat = 0

    /// It lies over the text, which goes aside by as much as it is wide.
    private func makeRoom() {
        guard let scroll = scrollView, room != ruleThickness else { return }
        let clip = scroll.contentView
        let x = clip.bounds.minX
        scroll.tile()
        // The text has as much less to fill, or it would scroll by that.
        if let editor { editor.setFrameSize(editor.frame.size) }
        clip.setBoundsOrigin(NSPoint(x: x <= -room ? -ruleThickness : x + room - ruleThickness, y: clip.bounds.minY))
        room = ruleThickness
        scroll.reflectScrolledClipView(clip)
    }

    /// The number of the line that `location` is in.
    func number(at location: Int) -> Int {
        var (low, high) = (0, starts.count)
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= location { low = middle } else { high = middle }
        }
        return low + 1
    }

    /// The editor has had no width, where its text cannot stay beside the
    /// numbers: a long line is under them once there is one.
    private var hadNoWidth = true

    @objc private func moved() {
        needsDisplay = true
        guard let clip = scrollView?.contentView else { return }
        if clip.bounds.width == 0 { hadNoWidth = true } else if hadNoWidth { needsLayout = true }
    }

    /// Not as soon as it has a width: the scroll view still moves the text
    /// after it says so.
    override func layout() {
        super.layout()
        guard hadNoWidth, let scroll = scrollView, scroll.contentView.bounds.width > 0 else { return }
        hadNoWidth = false
        scroll.contentView.setBoundsOrigin(NSPoint(x: -ruleThickness, y: scroll.contentView.bounds.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Each line's number and where its first row is, in the editor, for the rows in `visible`.
    func lines(in visible: NSRect) -> [(number: Int, row: NSRect)] {
        guard let editor, let layout = editor.layoutManager, let container = editor.textContainer else { return [] }
        let length = editor.textStorage?.length ?? 0
        let origin = editor.textContainerOrigin
        // However far sideways it is scrolled.
        let rows = NSRect(x: 0, y: visible.minY - origin.y, width: visible.maxX, height: visible.height)
        let shown = layout.characterRange(
            forGlyphRange: layout.glyphRange(forBoundingRect: rows, in: container), actualGlyphRange: nil)
        var found: [(number: Int, row: NSRect)] = []
        for number in number(at: min(shown.location, length))...starts.count {
            let start = starts[number - 1]
            guard start <= NSMaxRange(shown), start <= length else { break }
            var row: NSRect
            if start < length {
                row = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: start), effectiveRange: nil)
            } else {
                // The empty one at the end, which has no characters.
                row = layout.extraLineFragmentRect
                if row.height == 0 { row.size.height = layout.defaultLineHeight(for: font) }
            }
            found.append((number, row.offsetBy(dx: origin.x, dy: origin.y)))
        }
        return found
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
        guard let editor else { return }
        let number = number(at: editor.selectedRange().location)
        for line in lines(in: editor.visibleRect) {
            let label = NSAttributedString(
                string: String(line.number),
                attributes: [
                    .font: font,
                    .foregroundColor: marks[line.number] ?? color.withAlphaComponent(line.number == number ? 0.85 : 0.4),
                ])
            let size = label.size()
            let y = convert(NSPoint(x: 0, y: line.row.minY), from: editor).y
            label.draw(at: NSPoint(x: Self.padding, y: y + ((line.row.height - size.height) / 2).rounded()))
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {}
}

extension NSTextView {
    /// Colors an editor to look like a place to write: slightly lighter than
    /// a dark pane or darker than a light one, and the gutter a little more.
    func standOut(from pane: NSColor, text: NSColor, numbers: LineNumbers?) {
        let own = pane.blended(withFraction: 0.03, of: text) ?? pane
        backgroundColor = own
        enclosingScrollView?.backgroundColor = own
        numbers?.fill = pane.blended(withFraction: 0.08, of: text) ?? pane
        numbers?.color = text
    }
}
