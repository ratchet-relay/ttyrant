import AppKit
import SwiftUI

/// Code to write, in color, in a language.
struct CodeEditor: NSViewRepresentable {
    /// The language of the text, with what the language reads, for the view
    /// that shows it.
    struct Language {
        /// The view to write in, for an owner that has to reach it.
        var view: CodeTextView?
        /// Gives a view its language. What it answers is kept as long as the view.
        let make: @MainActor (CodeTextView) -> AnyObject
        /// Brings what the language reads up to date, in what `make` answered.
        var update: @MainActor (AnyObject) -> Void = { _ in }
    }

    /// What a save came back with, for the text that was saved.
    struct Mark: Equatable {
        var text: String
        var range: NSRange
        var message: String
    }

    @Binding var text: String
    let label: String
    var isEditable = true
    let language: Language
    let look: CodeTextView.Look
    /// Of the pane it is in; its own stands out from it, to look like a place to write.
    let background: NSColor
    var mark: Mark?

    final class Coordinator {
        var language: AnyObject?
        var mark: Mark?
    }

    private static let saving = "save"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let view = language.view ?? CodeTextView()
        let scroll = NSScrollView()
        view.fill(scroll)
        view.setAccessibilityLabel(label)
        context.coordinator.language = language.make(view)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CodeTextView else { return }
        let binding = $text
        view.onEdit = { [weak view] in
            guard let view, binding.wrappedValue != view.string else { return }
            binding.wrappedValue = view.string
        }
        view.isEditable = isEditable
        if let made = context.coordinator.language { language.update(made) }
        view.standOut(from: background, text: look.text, numbers: view.lineNumbers)
        if view.string != text {
            view.string = text
            // What it could undo was in the text before.
            view.undoManager?.removeAllActions()
        }
        view.insertionPointColor = look.text
        // Only when it is another: coloring again closes the list of completions.
        view.look = look
        guard mark != context.coordinator.mark else { return }
        context.coordinator.mark = mark
        guard let mark, view.string == mark.text else { return view.setProblems([], from: Self.saving) }
        view.setProblems([CodeProblem(range: mark.range, message: mark.message, version: view.version)], from: Self.saving)
        view.scrollRangeToVisible(mark.range)
    }
}
