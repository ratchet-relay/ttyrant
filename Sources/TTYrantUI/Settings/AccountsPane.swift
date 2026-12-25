import Accounts
import SwiftUI
import TTYrantKit

/// Every account TTYrant supports, and the only place to sign in to one.
struct AccountsPane: View {
    let store: AccountStore
    let agents: AgentStore
    let appearance: AppearanceStore
    let plugins: PluginStore

    var body: some View {
        SettingsPage(section: .accounts) {
            gitHub
            gitHubCLI
            ForEach(plugins.entries) { entry in
                if let account = entry.ownAccount {
                    PluginAccountSection(store: plugins, entry: entry, account: account)
                }
            }
        }
        .task { await store.check() }
    }

    // MARK: GitHub

    private var gitHub: some View {
        Section {
            HStack(spacing: 10) {
                IconView(.gitHub, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("GitHub").fontWeight(.medium)
                    standing.font(.callout)
                }
                Spacer()
                if store.work != nil { ProgressView().controlSize(.small) }
                buttons
            }
            .padding(.vertical, 2)
            if let problem = store.problem { ProblemText(problem).textSelection(.enabled) }
            // Signing out here does not sign out of the GitHub CLI.
            if store.gitHub == .signedOut, store.work == nil, agents.gitHub == .ready {
                Text("TTYrant uses the GitHub CLI's sign-in while you are not signed in here. To end that too, run gh auth logout.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if case .signedIn = store.gitHub {
                LabeledContent {
                    Link("Open GitHub…", destination: store.reviewPage)
                } label: {
                    Text("Organizations")
                    Text("Some need an owner to approve TTYrant before it can reach their private repositories.")
                }
                if agents.gitHub == .ready || !appearance.appearance.gitHubFallsBackToCLI {
                    Toggle(isOn: appearance.setting(\.gitHubFallsBackToCLI)) {
                        Text("Use the GitHub CLI where TTYrant is not approved")
                        Text("Issues and pull requests an organization keeps from TTYrant are read with the GitHub CLI's sign-in, if it is the same user's. This goes around the organization's decision, so turn it off if its rules do not allow it.")
                    }
                }
            }
        } footer: {
            Text("GitHub has no read-only access to private repositories, so signing in also allows writing to them. The sign-in is kept in your Keychain and is never given to terminals or agents.")
        }
    }

    @ViewBuilder private var standing: some View {
        if store.work == .signingIn {
            Text("Approve TTYrant in the browser…").foregroundStyle(.secondary)
        } else {
            switch store.gitHub {
            case nil: Text(store.work == nil ? "Unknown" : "Checking…").foregroundStyle(.secondary)
            case .signedOut:
                Text(store.canSignIn ? "Not signed in" : "This build of TTYrant cannot sign in to GitHub.")
                    .foregroundStyle(.secondary)
            case .signedIn(let login): Text("Signed in as \(login)").foregroundStyle(.secondary).textSelection(.enabled)
            case .expired(let login):
                Text("The sign-in as \(login) has expired or was revoked.").foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if store.work == .signingIn {
            Button("Cancel") { Task { await store.cancelSignIn() } }
        } else {
            switch store.gitHub {
            case .signedIn:
                Button("Check Again") { Task { await store.check() } }.disabled(store.work != nil)
                Button("Sign Out") { Task { await store.signOut() } }.disabled(store.work == .signingOut)
            case .expired:
                Button("Sign Out") { Task { await store.signOut() } }.disabled(store.work == .signingOut)
                signIn("Sign In Again")
            case .signedOut: signIn("Sign In with GitHub")
            case nil:
                Button("Check Again") { Task { await store.check() } }.disabled(store.work != nil)
            }
        }
    }

    private func signIn(_ title: String) -> some View {
        Button(title) { Task { await store.signIn() } }
            .buttonStyle(.borderedProminent)
            .disabled(!store.canSignIn || store.work == .signingOut)
    }

    // MARK: The GitHub CLI

    private var gitHubCLIStanding: String {
        switch agents.gitHub {
        case nil: "Checking…"
        case .missing: "Not found"
        case .signedOut: "Found, not signed in"
        case .ready: "Found and signed in"
        case .unreachable: "Found, but GitHub could not be reached"
        }
    }

    private var gitHubCLI: some View {
        Section {
            LabeledContent("GitHub CLI") {
                HStack(spacing: 10) {
                    Text(agents.isCheckingGitHub ? "Checking…" : gitHubCLIStanding)
                    Button("Check Again") { agents.checkGitHub() }
                        .disabled(agents.isCheckingGitHub)
                }
            }
            if let command = agents.gitHub?.remedy {
                LabeledContent(agents.gitHub == .missing ? "To install it, run" : "To sign in, run") {
                    CopyableCommand(command: command)
                }
            }
        } footer: {
            Text("You do not need the GitHub CLI once you are signed in to GitHub above. Until then, TTYrant uses its sign-in to github.com to show pull requests and issues.")
        }
    }
}
