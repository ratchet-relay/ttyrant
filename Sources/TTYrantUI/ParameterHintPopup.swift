import AppKit
import DatabaseDriver

/// What the call at the cursor takes, in a strip above its line, or what the
/// argument being written is, to the right of a later line of the call. It
/// takes no clicks and no keys.
@MainActor
final class ParameterHintPopup {
    private static let widest: CGFloat = 620
    private static let mostLines = 6
    private static let inset = NSSize(width: 8, height: 5)

    /// Where it goes. All of it is on the screen.
    enum Place: Equatable {
        /// Over the call's parenthesis, with everything the call takes.
        case above(NSRect)
        /// By a later line of the call, with only the argument being written.
        case beside(Line)
    }

    /// A line of a call, after the one it opens on.
    struct Line: Equatable {
        /// Where its text starts, in UTF-16 units.
        var start: Int
        /// The cursor in it.
        var cursor: NSRect
        /// Where the longest of it and the lines directly above and below
        /// ends: infinite when one of them fills the editor.
        var end: CGFloat
        /// The part of the editor in view.
        var editor: NSRect
    }

    private(set) var hint: SQLParameterHint?
    /// Where it is on the screen, while it is open.
    var frame: NSRect? { isOpen ? panel?.frame : nil }
    /// How far into the editor it is, beside which line of which call. It
    /// stays there until the typing gets close.
    private var kept: (open: Int, line: Int, x: CGFloat)?
    private let label = NSTextField(wrappingLabelWithString: "")
    private let box = NSBox()
    private var panel: NSPanel?

    var isOpen: Bool { hint != nil }
    /// What it says, a line for each overload.
    var text: NSAttributedString { label.attributedStringValue }

    init() {
        label.isSelectable = false
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 6
        box.borderWidth = 1
        box.contentViewMargins = .zero
        let content = NSView()
        content.addSubview(label)
        box.contentView = content
    }

    /// Shows it at `place`, clear of `list`, the completions when they are
    /// open.
    func show(
        _ hint: SQLParameterHint, at place: Place, avoiding list: NSRect?, of parent: NSWindow, font: NSFont,
        background: NSColor, colors: SQLColors
    ) {
        self.hint = hint
        let fill = background.blended(withFraction: 0.07, of: colors.text) ?? background
        box.fillColor = fill
        box.borderColor = colors.text.withAlphaComponent(0.2)
        label.attributedStringValue =
            switch place {
            case .above: Self.text(hint, font: font, colors: colors, on: fill)
            case .beside: Self.currentText(hint, font: font, colors: colors, on: fill)
            }
        let room = NSSize(width: Self.widest - Self.inset.width * 2, height: .greatestFiniteMagnitude)
        let fitting = label.sizeThatFits(room)
        let size = NSSize(width: fitting.width.rounded(.up), height: fitting.height.rounded(.up))
        label.frame = NSRect(origin: NSPoint(x: Self.inset.width, y: Self.inset.height), size: size)
        var frame = NSRect(
            x: 0, y: 0, width: size.width + Self.inset.width * 2 + 2, height: size.height + Self.inset.height * 2 + 2)
        var isBeside = false
        switch place {
        case .above(let anchor):
            kept = nil
            frame.origin = NSPoint(x: anchor.minX - Self.inset.width, y: anchor.maxY + 3)
        case .beside(let line):
            let before = kept.flatMap { $0.open == hint.open && $0.line == line.start ? $0.x + line.editor.minX : nil }
            let letter = ("0" as NSString).size(withAttributes: [.font: font]).width
            if let x = Self.besideX(end: line.end, width: frame.width, edge: line.editor.maxX, kept: before, letter: letter) {
                isBeside = true
                kept = (hint.open, line.start, x - line.editor.minX)
                frame.origin = NSPoint(x: x, y: (line.cursor.midY - frame.height / 2).rounded())
            } else {
                // At the right, where it covers the least and typing does not move it.
                kept = nil
                frame.origin = NSPoint(x: max(line.editor.maxX - frame.width, line.editor.minX), y: line.cursor.maxY + 3)
            }
        }
        if let list, list.intersects(frame) {
            // The list goes above its word when there is no room below.
            let isListAbove = isBeside && list.midY > frame.midY
            frame.origin.y = isListAbove ? list.minY - 3 - frame.height : list.maxY + 3
        }
        if let screen = (parent.screen ?? .main)?.visibleFrame {
            frame.origin.x = max(min(frame.minX, screen.maxX - frame.width), screen.minX)
            frame.origin.y = min(frame.minY, screen.maxY - frame.height)
        }
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.appearance = parent.effectiveAppearance
        panel.setFrame(frame, display: true)
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
    }

    func close() {
        guard isOpen else { return }
        hint = nil
        kept = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = UnfocusedPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.contentView = box
        return panel
    }

    /// Where it starts beside text that ends at `end`: where it was, until
    /// the text is within two letters of it, then eight letters on, or less
    /// when the editor ends before that. Nil when it does not fit.
    static func besideX(end: CGFloat, width: CGFloat, edge: CGFloat, kept: CGFloat?, letter: CGFloat) -> CGFloat? {
        let nearest = end + letter * 2
        let farthest = edge - width
        guard nearest <= farthest else { return nil }
        if let kept, kept >= nearest, kept <= farthest { return kept }
        return min(end + letter * 8, farthest)
    }

    /// How strong everything is but the argument being written, and how much
    /// of that is left for an overload that no longer fits.
    static let faint: CGFloat = 0.6
    private static let unfit: CGFloat = 0.6

    private static func bold(_ font: NSFont, _ colors: SQLColors) -> [NSAttributedString.Key: Any] {
        [.font: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), .foregroundColor: colors.parameter]
    }

    /// A solid color, which comes out the same even when it is drawn twice.
    static func faintColor(_ colors: SQLColors, on fill: NSColor, _ strength: CGFloat = faint) -> NSColor {
        fill.blended(withFraction: strength, of: colors.text) ?? colors.text.withAlphaComponent(strength)
    }

    private static func plain(
        _ font: NSFont, _ colors: SQLColors, on fill: NSColor, _ strength: CGFloat = faint
    ) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: faintColor(colors, on: fill, strength)]
    }

    /// Spaces that do not break, so a line ends between two parameters.
    private static func unbroken(_ text: String) -> String { text.replacingOccurrences(of: " ", with: "\u{a0}") }

    /// All that the call takes, a line for each overload. The argument being
    /// written is bold and in color, and the rest is fainter.
    static func text(_ hint: SQLParameterHint, font: NSFont, colors: SQLColors, on fill: NSColor) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let shown = hint.overloads.prefix(mostLines)
        for (line, overload) in shown.enumerated() {
            let plain = plain(font, colors, on: fill, overload.fits ? faint : faint * unfit)
            func add(_ string: String) { text.append(NSAttributedString(string: string, attributes: plain)) }
            if line > 0 { add("\n") }
            add(overload.routine.name + "(")
            for (index, parameter) in (overload.routine.parameters ?? []).enumerated() {
                if index > 0 { add(", ") }
                let isCurrent = overload.fits && index == overload.current
                text.append(NSAttributedString(
                    string: unbroken(SQLParameterHint.text(parameter)), attributes: isCurrent ? bold(font, colors) : plain))
            }
            add(")")
        }
        if hint.overloads.count > shown.count {
            text.append(NSAttributedString(string: "\n\(hint.overloads.count - shown.count) more", attributes: plain(font, colors, on: fill)))
        }
        return text
    }

    /// Only the argument being written, and its place.
    static func currentText(_ hint: SQLParameterHint, font: NSFont, colors: SQLColors, on fill: NSColor) -> NSAttributedString {
        let current = hint.current
        let text = NSMutableAttributedString()
        if let parameter = current.parameter {
            text.append(NSAttributedString(string: unbroken(parameter + "  "), attributes: bold(font, colors)))
        }
        text.append(NSAttributedString(string: unbroken(current.place), attributes: plain(font, colors, on: fill)))
        return text
    }
}
