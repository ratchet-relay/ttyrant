import AppKit

/// The line under a query's results: one line, whatever it says, with all of it in its tooltip.
final class StatusText: NSTextField {
    private var parts: [QueryText.Part] = []
    /// What a click does. Without it, the text can be selected.
    var onClick: (() -> Void)? {
        didSet {
            isSelectable = onClick == nil
            setAccessibilityRole(onClick == nil ? .staticText : .link)
            window?.invalidateCursorRects(for: self)
        }
    }

    init() {
        super.init(frame: .zero)
        isEditable = false
        isBordered = false
        drawsBackground = false
        isSelectable = true
        // Or a click to select takes the colors off.
        allowsEditingTextAttributes = true
        maximumNumberOfLines = 1
        cell?.lineBreakMode = .byTruncatingTail
        cell?.usesSingleLineMode = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ parts: [QueryText.Part]) {
        self.parts = parts
        toolTip = parts.map(\.text).joined(separator: "\n")
        fill()
    }

    func apply(font: NSFont, text: NSColor) {
        self.font = font
        textColor = text
        fill()
    }

    private func fill() {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let line = NSMutableAttributedString()
        for part in parts {
            func add(_ text: String, _ color: NSColor) {
                line.append(NSAttributedString(string: text, attributes: [
                    .font: font ?? .systemFont(ofSize: 12), .foregroundColor: color, .paragraphStyle: style,
                ]))
            }
            let plain = textColor ?? .textColor
            if line.length > 0 { add(" · ", plain) }
            let color = switch part.kind {
            case .plain: plain
            case .notice: NSColor.systemOrange
            case .error: NSColor.systemRed
            }
            add(QueryText.oneLine(part.text), color)
        }
        attributedStringValue = line
    }

    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }

    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) } else { super.resetCursorRects() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return onClick != nil
    }
}

/// Turns before a `StatusText` while something is waited on, and takes no room otherwise. No higher than its line.
final class LineSpinner: NSProgressIndicator {
    var isTurning = false {
        didSet {
            guard isTurning != oldValue else { return }
            isHidden = !isTurning
            if isTurning { startAnimation(nil) } else { stopAnimation(nil) }
        }
    }

    init() {
        super.init(frame: .zero)
        style = .spinning
        controlSize = .small
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize { NSSize(width: 14, height: 14) }
}
