import SwiftTermEngine
import SwiftUI
import TTYrantKit

/// The terminal's find bar at the top right of a tab that is not a terminal,
/// above what it finds in, so that it covers none of it.
struct FindBar: View {
    @Binding var text: String
    @Binding var options: SearchQuery.Options
    /// Goes up each time the field is to take the keyboard.
    let focuses: Int
    /// Goes to the next match (1) or the one before (-1).
    let step: (Int) -> Void
    let close: () -> Void

    var body: some View {
        Bar(text: $text, options: $options, focuses: focuses, step: step, close: close)
            .frame(maxWidth: 520)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(8)
    }

    private struct Bar: NSViewRepresentable {
        @Binding var text: String
        @Binding var options: SearchQuery.Options
        let focuses: Int
        let step: (Int) -> Void
        let close: () -> Void

        final class Coordinator { var focuses: Int? }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> FindBarView {
            var chosen = FindBarView.Options()
            chosen.caseSensitive = options.isCaseSensitive
            chosen.regex = options.isRegex
            chosen.wholeWord = options.isWholeWord
            return FindBarView(options: chosen)
        }

        func updateNSView(_ view: FindBarView, context: Context) {
            view.text = text
            view.onChange = { typed, chosen in
                // One at a time, each only when it changed: each looks anew.
                let new = SearchQuery.Options(
                    isCaseSensitive: chosen.caseSensitive, isRegex: chosen.regex, isWholeWord: chosen.wholeWord)
                if options != new { options = new }
                if text != typed { text = typed }
            }
            view.onStep = { step($0 ? 1 : -1) }
            view.onClose = close
            if context.coordinator.focuses != focuses {
                context.coordinator.focuses = focuses
                view.focus()
            }
        }
    }
}
