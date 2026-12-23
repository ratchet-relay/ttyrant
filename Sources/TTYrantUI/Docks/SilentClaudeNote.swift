import SwiftUI

/// Says that Claude runs in panes the agent list knows nothing about, and why.
struct SilentClaudeNote: View {
    /// How many such panes there are.
    let count: Int
    var show: () -> Void = {}
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(count == 1
                    ? "Claude is running in a pane but not reporting to TTYrant."
                    : "Claude is running in \(count) panes but not reporting to TTYrant.")
                    .foregroundStyle(Color.ink(0.88))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PanelHeaderButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            Text("It may be waiting for an answer before it starts. If not, its hooks may be turned off, by its settings or your organization's.")
                .foregroundStyle(Color.ink(0.6))
                .fixedSize(horizontal: false, vertical: true)
            Button("Show Pane", action: show)
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.ink(1, opacity: 0.06)))
    }
}
