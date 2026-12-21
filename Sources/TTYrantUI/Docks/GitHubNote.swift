import AppKit
import SwiftUI
import TTYrantKit

/// Stands where pull requests would, when `gh` is missing or signed out:
/// what to run to see them.
struct GitHubNote: View {
    let standing: GitHubCLI.Standing
    let command: String
    var isChecking = false
    var check: () -> Void = {}
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(standing == .missing
                    ? "Install the GitHub CLI to see pull requests:"
                    : "Sign in to the GitHub CLI to see pull requests:")
                    .foregroundStyle(Color.ink(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PanelHeaderButton(symbol: "xmark", help: "Dismiss", action: dismiss)
            }
            HStack(spacing: 8) {
                CopyableCommand(command: command)
                Button(isChecking ? "Checking…" : "Check Again", action: check)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.ink(0.6))
                    .disabled(isChecking)
                    .help("Look for the GitHub CLI again")
            }
            .textSelection(.disabled)
        }
    }
}

/// A command to run in a terminal; a click copies it.
struct CopyableCommand: View {
    let command: String
    @State private var isCopied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            isCopied = true
        } label: {
            HStack(spacing: 6) {
                Text(command).monospaced()
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc").imageScale(.small)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Copy")
        .accessibilityLabel("Copy \(command)")
        .task(id: isCopied) {
            guard isCopied else { return }
            try? await Task.sleep(for: .seconds(2))
            isCopied = false
        }
    }
}
