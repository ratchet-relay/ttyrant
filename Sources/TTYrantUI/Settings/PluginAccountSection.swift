import PluginHost
import SettingFields
import SwiftUI

/// An account a plugin adds to the Accounts page, drawn from its manifest.
/// The plugin does the signing in; the app keeps what it takes.
struct PluginAccountSection: View {
    let store: PluginStore
    let entry: PluginStore.Entry
    let account: PluginSettings.Account

    /// What is typed. Nothing is saved or sent before Sign In is pressed: a
    /// secret must not go to an address that is half typed.
    @State private var drafts: [String: String] = [:]
    /// Whether the form is up for an account that is signed in to.
    @State private var signsInAgain = false
    @State private var isWorking = false
    /// A form just opened does not complain of what is missing.
    @State private var wasTried = false

    private var use: PluginStore.AccountUse { entry.accountUse }
    private var showsForm: Bool { entry.hasReadSecrets && (use.needsSignIn || signsInAgain) }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                PluginAccountMark(entry: entry, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name).fontWeight(.medium)
                    Text(use.text)
                        .font(.callout)
                        .foregroundStyle(use.isProblem ? .red : .secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if isWorking || entry.isAsking { ProgressView().controlSize(.small) }
                buttons
            }
            .padding(.vertical, 2)
            // On the row that is always there: on the section, each of its rows would do it.
            .loadsSettings(of: entry, in: store)
            if showsForm { form }
        } footer: {
            if showsForm, account.description != nil || account.link != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let description = account.description { Text(description) }
                    if let link = account.link { Link(link.label, destination: link.url) }
                }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if !use.needsSignIn {
            if use.isProblem, !signsInAgain { Button("Sign In Again") { signsInAgain = true } }
            Button("Check Again") { Task { await store.ask(entry) } }.disabled(isWorking || entry.isAsking)
            Button("Sign Out") {
                signsInAgain = false
                run { await store.signOut(of: entry) }
            }
            .disabled(isWorking)
        }
    }

    @ViewBuilder private var form: some View {
        ForEach(account.fields, id: \.id) { field in
            VStack(alignment: .leading, spacing: 4) {
                let text = Binding(get: { value(field) }, set: { drafts[field.id] = $0 })
                let prompt = field.placeholder.isEmpty ? nil : Text(field.placeholder)
                Group {
                    if field.kind == .secret {
                        SecureField(field.label, text: text, prompt: prompt)
                    } else {
                        TextField(field.label, text: text, prompt: prompt)
                    }
                }
                .onSubmit(signIn)
                if wasTried { ProblemText(field.problem(with: value(field))) }
            }
        }
        HStack {
            Spacer()
            if signsInAgain { Button("Cancel") { reset() } }
            Button("Sign In", action: signIn)
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
        }
    }

    /// A secret that is saved is not put in the field: it is typed anew.
    private func value(_ field: SettingField) -> String {
        drafts[field.id] ?? (field.kind == .secret ? "" : entry.values[field.id] ?? "")
    }

    private func signIn() {
        wasTried = true
        guard !isWorking, account.fields.allSatisfy({ $0.problem(with: value($0)) == nil }) else { return }
        let values = Dictionary(uniqueKeysWithValues: account.fields.map { ($0.id, value($0)) })
        // Stays up when it did not work, with what was typed.
        signsInAgain = true
        run {
            await store.signIn(to: entry, with: values)
            if !entry.accountUse.isProblem { reset() }
        }
    }

    private func reset() {
        drafts = [:]
        signsInAgain = false
        wasTried = false
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        isWorking = true
        Task {
            await work()
            isWorking = false
        }
    }
}

/// Stands for a plugin's account as GitHub's mark does for that one: the plugin's mark, or its logo without one.
struct PluginAccountMark: View {
    let entry: PluginStore.Entry
    let size: CGFloat

    var body: some View {
        if let mark = entry.mark {
            Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
        } else {
            PluginLogo(logo: entry.logo, size: size)
        }
    }
}

extension PluginStore {
    /// How a plugin's own account stands, in words.
    struct AccountUse: Equatable {
        var text: String
        var isProblem = false
        var needsSignIn = false
    }
}

extension PluginStore.Entry {
    var accountUse: PluginStore.AccountUse {
        guard hasReadSecrets else { return .init(text: "Checking…") }
        if !unreadable.isEmpty {
            return .init(text: "The sign-in could not be read from the Keychain. Sign in again.", isProblem: true, needsSignIn: true)
        }
        guard isSignedIn else { return .init(text: "Not signed in", needsSignIn: true) }
        if canRestart { return .init(text: statusText, isProblem: true) }
        switch standing {
        case .success(let answers):
            guard let answer = answers[PluginSettings.accountStatus] else { return .init(text: "Unknown") }
            return .init(text: answer.text, isProblem: answer.isProblem)
        case .failure(let problem): return .init(text: problem.text, isProblem: true)
        case nil: return .init(text: isAsking ? "Checking…" : "Unknown")
        }
    }
}
