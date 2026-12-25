import SwiftUI
import TTYrantKit

/// Asks which type of macro to make.
struct NewMacroChooser: View {
    let choose: (Macro.Kind) -> Void
    let cancel: () -> Void

    var body: some View {
        DialogChooser(
            title: "New Macro", question: "What should it run?",
            choices: [
                .init(
                    id: "command", title: "CLI", icon: .terminal, color: Color(hex: 0xffa526),
                    note: "A command or a script, in a new terminal tab"),
                .init(
                    id: "query", title: "SQL", icon: .database, color: Color(hex: 0xffa526),
                    note: "A query on one of your connections, in a query tab"),
            ],
            choose: { choose($0 == "query" ? .query : .command) }, cancel: cancel)
    }
}
