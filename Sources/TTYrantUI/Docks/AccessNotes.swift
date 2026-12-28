import AppKit
import SwiftUI

/// Stands where pull requests would, or under those last known, when the
/// plugin that looks them up has no sign-in: its own words for what to do,
/// the way to the Accounts page, and a command to copy where one helps.
struct SignInNote: View {
    let message: String
    /// What puts it right when run in a terminal, as the plugin gave it.
    var command: String?
    /// Opens the Accounts page of Settings.
    var showAccounts: (() -> Void)?
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message)
                    .foregroundStyle(Color.part(.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                IconButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            if let command { CopyableCommand(command: command).textSelection(.disabled) }
            if let showAccounts {
                Button("Open Accounts…", action: showAccounts)
                    .help("Open the Accounts page in Settings")
                    .textSelection(.disabled)
            }
        }
    }
}

/// Why something could not be looked up, and where to do something about it.
struct AccessNote: View {
    let message: String
    var page: URL?
    var button = "Open in Browser"
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(message)
                    .foregroundStyle(Color.part(.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                IconButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            if let page, page.scheme == "https" {
                Button(button) { NSWorkspace.shared.open(page) }
                    .help(page.absoluteString)
            }
        }
        .textSelection(.disabled)
    }
}

/// A plugin's sign-in could not be read from the Keychain, and what the user can do about it.
struct SignInTrouble {
    var message: String
    /// It is being read again.
    var isBusy = false
    /// Reads it again, for which macOS may ask the user.
    var tryAgain: () -> Void = {}
}

/// Says that a sign-in could not be read, and offers what to do about it.
struct SignInTroubleNote: View {
    let trouble: SignInTrouble
    /// Nil where it stays for as long as it is so.
    var dismiss: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(trouble.message)
                    .foregroundStyle(Color.part(.secondaryText))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let dismiss { IconButton(icon: .dismiss, help: "Dismiss", action: dismiss) }
            }
            Button("Try Again", action: trouble.tryAgain)
                .help("Read the sign-in from the Keychain again")
                .disabled(trouble.isBusy)
        }
        .textSelection(.disabled)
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
                IconView(isCopied ? .checkmark : .copy, size: 14)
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
