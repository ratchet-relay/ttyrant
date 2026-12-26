import AppKit
import SwiftUI
import TTYrantKit

/// An editor for a bash script, in color. It completes commands, variables,
/// a macro's arguments and paths: Tab fills one in.
struct BashEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String
    /// What `{$` can be followed by.
    var arguments: [MacroArgument] = []
    let colors: EditorColors
    let font: NSFont
    let textColor: NSColor
    /// Of the pane it is in; its own stands out from it, to look like a place to write.
    let background: NSColor

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let view = BashTextView()
        view.fill(scroll)
        view.setAccessibilityLabel(label)
        view.shellNames = .standard
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? BashTextView else { return }
        let binding = $text
        view.onEdit = { [weak view] in
            guard let view, binding.wrappedValue != view.string else { return }
            binding.wrappedValue = view.string
        }
        if view.string != text {
            view.string = text
            // What it could undo was in the text before.
            view.undoManager?.removeAllActions()
        }
        view.arguments = arguments
        view.insertionPointColor = textColor
        view.look = .init(font: font, text: textColor, colors: colors)
        view.standOut(from: background, text: textColor, numbers: view.lineNumbers)
    }
}

final class BashTextView: CodeTextView {
    /// Where `~` is; tests have their own.
    var home = NSHomeDirectory()
    var arguments: [MacroArgument] = []
    /// The programs and variables of the user's shell. Without it, only what
    /// the script and bash have is offered.
    var shellNames: ShellNames?
    private let reading = FolderListing()
    var folder: FolderListing { (language?.completer as? BashCompleter)?.folder ?? reading }

    override func fill(_ scroll: NSScrollView, isToRead: Bool = false) {
        super.fill(scroll, isToRead: isToRead)
        language = .bash(BashContext(
            arguments: { [weak self] in self?.arguments ?? [] }, shellNames: { [weak self] in self?.shellNames },
            home: { [weak self] in self?.home ?? NSHomeDirectory() }))
    }
}
