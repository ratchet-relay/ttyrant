import AppKit

/// The drop-down of a cell in the designer's grids: the pop-up button of
/// macOS. In a `FormLook` its arrows are in a small bubble, and the whole button
/// shows under the pointer. Its menu is made when it opens, and what it
/// shows is set apart from that, as a cell can say more than one choice does.
final class GridPopUpButton: NSPopUpButton {
    var menuToOpen: () -> NSMenu? = { nil }

    /// One choice of several is a pop-up, whose arrows point both ways. Where
    /// more than one can be picked, or none shows as picked, it pulls down.
    init(pullsDown: Bool, label: String) {
        super.init(frame: .zero, pullsDown: pullsDown)
        autoenablesItems = false
        let cell = cell as? NSPopUpButtonCell
        cell?.lineBreakMode = .byTruncatingTail
        // The menu comes with its own check marks.
        cell?.altersStateOfSelectedItem = false
        addItem(withTitle: "")
        if !pullsDown { cell?.usesItemFromMenu = false }
        setAccessibilityLabel(label)
        // Sent before the menu is read, for the mouse and the keyboard alike.
        NotificationCenter.default.addObserver(
            self, selector: #selector(fillMenu), name: NSPopUpButton.willPopUpNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ text: NSAttributedString, color: NSColor, isEnabled: Bool) {
        self.isEnabled = isEnabled
        contentTintColor = color
        let cell = cell as? NSPopUpButtonCell
        // One that cannot be used is only its text. The arrows come before the
        // border: macOS picks the look as the border is set, and gives one
        // without arrows no bubble, but a filled button.
        cell?.arrowPosition = isEnabled ? .arrowAtBottom : .noArrow
        isBordered = isEnabled
        if pullsDown {
            // Its first item is its title, and is not in the menu.
            item(at: 0)?.attributedTitle = text
            synchronizeTitleAndSelectedItem()
        } else {
            let shown = NSMenuItem()
            shown.attributedTitle = text
            cell?.menuItem = shown
        }
        setAccessibilityValue(text.string)
        needsDisplay = true
    }

    /// Puts its text in line with the heading. The edge that shows under the
    /// pointer reaches a little into the column before, which leaves it room.
    func place(in bounds: NSRect) {
        let (left, right): (CGFloat, CGFloat) = isBordered ? (-6, 7) : (3, 3)
        let height = isBordered ? min(24, bounds.height) : bounds.height
        frame = NSRect(
            x: left, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - left - right, 0), height: height)
    }

    @objc private func fillMenu() {
        guard let menu, let new = menuToOpen() else { return }
        while menu.items.count > (pullsDown ? 1 : 0) { menu.removeItem(at: menu.items.count - 1) }
        for item in new.items {
            new.removeItem(item)
            menu.addItem(item)
        }
        // A pop-up opens with the choice that is picked over the cell.
        if !pullsDown { select(menu.items.first { $0.state == .on }) }
    }
}
