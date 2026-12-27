import AppKit
import SwiftUI

/// A dock panel that can hold the keyboard, for "Next in Side Panel" to go to.
@MainActor
protocol KeyboardPanel: NSView {}

extension KeyboardPanel {
    /// Whether the keyboard is in it: on its list, or in a text field of its.
    var hasKeyboard: Bool {
        (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false
    }

    func takeKeyboard() {
        guard let window, window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }
}

extension GitPanelHostingView: KeyboardPanel {}

/// A panel's view in AppKit. It holds the keyboard when it is given it, until
/// something else takes it; a click does not give it, so that the terminal
/// keeps the keyboard through one. Up and Down step through what it lists, and
/// Left and Right fold and unfold the group that is in.
class PanelHostingView<Content: View>: NSHostingView<Content>, KeyboardPanel {
    var onStep: (Int) -> Void = { _ in }
    /// Told to fold, or to unfold; nil for a panel with nothing to fold by a key.
    var onFold: ((Bool) -> Void)?
    /// Called on Return and Escape, to give the keyboard to the active pane.
    var onReturnKeyboard: () -> Void = {}

    override var acceptsFirstResponder: Bool { window?.firstResponder === self }

    /// False for a key it does nothing with.
    func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 126: onStep(-1)
        case 125: onStep(1)
        case 123, 124:
            guard let onFold else { return false }
            onFold(event.keyCode == 123)
        case 36, 76, 53: onReturnKeyboard()
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !handle(event) { super.keyDown(with: event) }
    }
}
