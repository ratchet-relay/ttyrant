import AppKit
import DatabaseDriver

/// What the call at the cursor takes, in a strip above its line. It takes no
/// clicks and no keys.
@MainActor
final class ParameterHintPopup {
    private static let widest: CGFloat = 620
    private static let mostLines = 6
    private static let inset = NSSize(width: 8, height: 5)

    private(set) var hint: SQLParameterHint?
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

    /// Shows it over `anchor`, on the screen, where the call's parenthesis
    /// is, and clear of `list`, the completions when they are open.
    func show(
        _ hint: SQLParameterHint, at anchor: NSRect, avoiding list: NSRect?, of parent: NSWindow, font: NSFont,
        background: NSColor, colors: SQLColors
    ) {
        self.hint = hint
        box.fillColor = background.blended(withFraction: 0.07, of: colors.text) ?? background
        box.borderColor = colors.text.withAlphaComponent(0.2)
        label.attributedStringValue = Self.text(hint, font: font, colors: colors)
        let room = NSSize(width: Self.widest - Self.inset.width * 2, height: .greatestFiniteMagnitude)
        let fitting = label.sizeThatFits(room)
        let size = NSSize(width: fitting.width.rounded(.up), height: fitting.height.rounded(.up))
        label.frame = NSRect(origin: NSPoint(x: Self.inset.width, y: Self.inset.height), size: size)
        var frame = NSRect(
            x: anchor.minX - Self.inset.width, y: anchor.maxY + 3,
            width: size.width + Self.inset.width * 2 + 2, height: size.height + Self.inset.height * 2 + 2)
        // The list goes above its word when there is no room below.
        if let list, list.intersects(frame) { frame.origin.y = list.maxY + 3 }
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

    /// The argument being written is bold, those that may be left out are
    /// fainter, and an overload that no longer fits is fainter still.
    static func text(_ hint: SQLParameterHint, font: NSFont, colors: SQLColors) -> NSAttributedString {
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let text = NSMutableAttributedString()
        func add(_ string: String, _ strength: CGFloat, isBold: Bool = false) {
            text.append(NSAttributedString(
                string: string,
                attributes: [.font: isBold ? bold : font, .foregroundColor: colors.text.withAlphaComponent(strength)]))
        }
        let shown = hint.overloads.prefix(mostLines)
        for (line, overload) in shown.enumerated() {
            if line > 0 { add("\n", 1) }
            let strength: CGFloat = overload.fits ? 1 : 0.5
            add(overload.routine.name + "(", 0.8 * strength)
            for (index, parameter) in (overload.routine.parameters ?? []).enumerated() {
                if index > 0 { add(", ", 0.8 * strength) }
                let isCurrent = overload.fits && index == overload.current
                // Its spaces do not break, so a line ends between two of them.
                add(
                    SQLParameterHint.text(parameter).replacingOccurrences(of: " ", with: "\u{a0}"), isCurrent ? 1 : (parameter.isOptional ? 0.55 : 0.8) * strength,
                    isBold: isCurrent)
            }
            add(")", 0.8 * strength)
            if let result = overload.routine.detail { add(" → " + result, 0.55 * strength) }
        }
        if hint.overloads.count > shown.count { add("\n\(hint.overloads.count - shown.count) more", 0.55) }
        return text
    }
}
