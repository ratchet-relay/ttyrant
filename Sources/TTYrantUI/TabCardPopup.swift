import AppKit
import TTYrantKit

/// Shows a tab's card under the tab. It takes no clicks and no keys, and
/// never the keyboard from the window it floats over.
@MainActor
final class TabCardPopup {
    static let width: CGFloat = 300
    private static let inset = NSSize(width: 12, height: 10)
    /// Between the card and the bottom of its tab.
    private static let gap: CGFloat = 4
    /// Above and below the line between what the tab is and what it does.
    private static let ruleGap: CGFloat = 9
    private static let lineGap: CGFloat = 3
    /// How many lines a text that wraps is given.
    private static let mostLines = 2

    /// What it shows, nil while it is closed.
    private(set) var card: TabCard?
    var isOpen: Bool { card != nil }
    /// Where it is on the screen, while it is open.
    var frame: NSRect? { isOpen ? panel?.frame : nil }
    /// Every text it shows, from the top.
    var texts: [String] { labels.map(\.stringValue) }
    /// The color the state is written in.
    var stateColor: NSColor? { state.isHidden ? nil : state.textColor }

    private let box = NSBox()
    private let content = FlippedView()
    private let title = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let rule = NSView()
    private let state = NSTextField(labelWithString: "")
    private var lines: [NSTextField] = []
    private var labels: [NSTextField] = []
    private var panel: NSPanel?

    init() {
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 10
        box.borderWidth = 1
        box.contentViewMargins = .zero
        box.contentView = content
        Self.wrap(title)
        // A long branch goes to a line of its own, under its directory.
        Self.wrap(detail)
        state.lineBreakMode = .byTruncatingTail
        rule.wantsLayer = true
        for view in [title, detail, rule, state] { content.addSubview(view) }
    }

    /// Shows `card` under `anchor`, a tab's place on the screen, in the
    /// colors of the theme. `font` is the font of the tab titles.
    func show(_ card: TabCard, under anchor: NSRect, of parent: NSWindow, font: NSFont) {
        self.card = card
        box.fillColor = NSColor.part(.tabBar)
        box.borderColor = NSColor.part(.separator)
        rule.layer?.backgroundColor = NSColor.part(.separator).cgColor
        let small = NSFont.systemFont(ofSize: font.pointSize - 1)

        title.stringValue = card.title
        title.font = .systemFont(ofSize: font.pointSize, weight: .semibold)
        title.textColor = NSColor.part(.text)
        detail.stringValue = card.detail ?? ""
        detail.font = small
        detail.textColor = NSColor.part(.secondaryText)
        detail.isHidden = card.detail == nil
        rule.isHidden = !card.hasStatus
        state.stringValue = card.state ?? ""
        state.font = .systemFont(ofSize: small.pointSize, weight: .medium)
        state.textColor = NSColor.part(card.tone.part)
        state.isHidden = card.state == nil

        while lines.count < card.lines.count {
            let label = NSTextField(wrappingLabelWithString: "")
            Self.wrap(label)
            content.addSubview(label)
            lines.append(label)
        }
        for (index, label) in lines.enumerated() {
            label.isHidden = index >= card.lines.count
            guard !label.isHidden else { continue }
            label.stringValue = card.lines[index]
            label.font = small
            label.textColor = NSColor.part(.secondaryText)
        }
        labels = ([title, detail, state] + lines).filter { !$0.isHidden }

        // Laid out from the top: the view is flipped.
        let width = Self.width - Self.inset.width * 2
        var y = Self.inset.height
        func place(_ label: NSTextField, wraps: Bool) {
            guard !label.isHidden else { return }
            let height = Self.height(of: label, width: width, lines: wraps ? Self.mostLines : 1)
            label.frame = NSRect(x: Self.inset.width, y: y, width: width, height: height)
            y += height + Self.lineGap
        }
        place(title, wraps: true)
        place(detail, wraps: true)
        y -= Self.lineGap
        if card.hasStatus {
            rule.frame = NSRect(x: 0, y: y + Self.ruleGap, width: Self.width, height: 1)
            y += Self.ruleGap * 2 + 1
            place(state, wraps: false)
            lines.forEach { place($0, wraps: true) }
            y -= Self.lineGap
        }
        let size = NSSize(width: Self.width, height: (y + Self.inset.height).rounded(.up))

        var frame = NSRect(
            origin: NSPoint(x: anchor.minX.rounded(), y: (anchor.minY - Self.gap - size.height).rounded()), size: size)
        if let screen = (parent.screen ?? .main)?.visibleFrame {
            frame.origin.x = max(min(frame.minX, screen.maxX - frame.width), screen.minX)
            frame.origin.y = max(frame.minY, screen.minY)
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
        card = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    /// Has a label wrap, and end its last line in an ellipsis when there is more.
    private static func wrap(_ label: NSTextField) {
        label.maximumNumberOfLines = mostLines
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
    }

    /// How tall a label is at `width`, with no more than `lines` lines.
    private static func height(of label: NSTextField, width: CGFloat, lines: Int) -> CGFloat {
        let font = label.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let line = NSLayoutManager().defaultLineHeight(for: font).rounded(.up)
        guard lines > 1 else { return line }
        let wanted = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? line
        return min(max(wanted.rounded(.up), line), line * CGFloat(lines))
    }

    private func makePanel() -> NSPanel {
        let panel = UnfocusedPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.contentView = box
        panel.setAccessibilityElement(false)
        return panel
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
