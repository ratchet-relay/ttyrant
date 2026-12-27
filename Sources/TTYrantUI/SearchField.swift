import AppKit
import SwiftUI

/// macOS's search field. Escape clears it, and does what it does elsewhere
/// once it is empty.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder = "Search"
    /// Up (-1) or Down (1) was pressed. False leaves the key to the field.
    var onStep: (Int) -> Bool = { _ in false }
    /// Return was pressed. Without it, Return does what it does in any search field.
    var onSubmit: (() -> Void)?
    /// Is given the field once it is made, to be able to move the keyboard there.
    var onMake: (NSSearchField) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        // The clear button only sends the action.
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed)
        field.sendsSearchStringImmediately = true
        onMake(field)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.view = self
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
            field.setAccessibilityLabel(placeholder)
        }
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var view: SearchField

        init(_ view: SearchField) { self.view = view }

        @objc func changed(_ field: NSSearchField) { take(field.stringValue) }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { take(field.stringValue) }
        }

        private func take(_ text: String) {
            if view.text != text { view.text = text }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.moveUp): return view.onStep(-1)
            case #selector(NSResponder.moveDown): return view.onStep(1)
            case #selector(NSResponder.insertNewline):
                guard let onSubmit = view.onSubmit else { return false }
                onSubmit()
                return true
            case #selector(NSResponder.cancelOperation):
                guard !control.stringValue.isEmpty else { return false }
                control.stringValue = ""
                take("")
                return true
            default: return false
            }
        }
    }
}
