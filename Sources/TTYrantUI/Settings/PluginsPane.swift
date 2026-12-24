import PluginHost
import SwiftUI

/// The plugins in a list, with the chosen one's details beside it.
struct PluginsPane: View {
    static let listWidth: CGFloat = 240

    let store: PluginStore
    let accounts: AccountStore
    let agents: AgentStore
    let showAccounts: () -> Void
    let openFile: (URL) -> Void

    @State var chosen: String?

    var body: some View {
        let entry = store.entries.first { $0.id == chosen } ?? store.entries.first
        VStack(alignment: .leading, spacing: 0) {
            Text(SettingsSection.plugins.title)
                .font(.system(size: 15, weight: .semibold))
                .padding(.leading, 20)
                .frame(height: SettingsView.titleBarHeight)
            if let entry {
                HStack(spacing: 0) {
                    PluginList(store: store, chosen: Binding(get: { entry.id }, set: { chosen = $0 }))
                        .frame(width: Self.listWidth)
                    Divider()
                    PluginDetails(
                        store: store, entry: entry, accounts: accounts, agents: agents, showAccounts: showAccounts,
                        openFile: openFile)
                        // So that one plugin's folds and scroll position are not the next one's.
                        .id(entry.id)
                }
            } else {
                Text("There are no plugins.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct PluginList: View {
    let store: PluginStore
    @Binding var chosen: String

    @FocusState private var hasFocus: Bool

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.entries) { row($0) }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .focusable()
            .focused($hasFocus)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { step(-1) }
            .onKeyPress(.downArrow) { step(1) }
            .onChange(of: chosen) { scroller.scrollTo(chosen) }
        }
    }

    private func row(_ entry: PluginStore.Entry) -> some View {
        let isChosen = entry.id == chosen
        return Button {
            chosen = entry.id
            hasFocus = true
        } label: {
            HStack(spacing: 8) {
                PluginLogo(entry: entry, size: 28).opacity(entry.isOn ? 1 : 0.5)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name).lineLimit(1)
                    if entry.needsAttention {
                        Label("Not working", icon: .warning, size: 11).font(.caption)
                    } else if let note = entry.isOn ? entry.version : "Off" {
                        Text(note)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(isChosen ? .white.opacity(0.8) : .secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 42)
            .foregroundStyle(isChosen ? Color.white : Color.primary)
            .background(isChosen ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(entry.name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .id(entry.id)
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        let ids = store.entries.map(\.id)
        guard let index = ids.firstIndex(of: chosen) else { return .ignored }
        chosen = ids[min(max(index + offset, 0), ids.count - 1)]
        return .handled
    }
}

private struct PluginLogo: View {
    let entry: PluginStore.Entry
    let size: CGFloat

    var body: some View {
        if let logo = entry.logo {
            // On white, as most logos are made for it.
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(.white)
                .frame(width: size, height: size)
                .overlay { Image(nsImage: logo).resizable().scaledToFit().padding(size * 0.14) }
        } else {
            SidebarTile(icon: entry.icon, color: .gray, size: size)
        }
    }
}

private struct PluginDetails: View {
    let store: PluginStore
    let entry: PluginStore.Entry
    let accounts: AccountStore
    let agents: AgentStore
    let showAccounts: () -> Void
    let openFile: (URL) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    PluginLogo(entry: entry, size: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name).font(.title2.bold())
                        let facts = [entry.maker, entry.version.map { "Version \($0)" }].compactMap { $0 }
                        if !facts.isEmpty {
                            Text(facts.joined(separator: " · ")).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Toggle(entry.name, isOn: Binding(
                        get: { entry.isOn && entry.supervisor != nil }, set: { store.turn(entry, on: $0) }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .disabled(entry.supervisor == nil)
                        .padding(.top, 4)
                }

                if let summary = entry.summary { Text(summary) }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if entry.needsAttention { IconView(.warning, size: 13).foregroundStyle(.orange) }
                    Text(entry.statusText)
                        .foregroundStyle(entry.needsAttention ? .primary : .secondary)
                }

                if let supervisor = entry.supervisor {
                    HStack {
                        if entry.canRestart { Button("Restart") { supervisor.restart() } }
                        Button("Show Log") {
                            Task {
                                await supervisor.log.prepareToShow()
                                openFile(supervisor.log.url)
                            }
                        }
                    }
                }

                ForEach(entry.accounts, id: \.self) { account in
                    Divider()
                    PluginAccountRow(account: account, accounts: accounts, agents: agents, showAccounts: showAccounts)
                }

                if entry.hasSettings {
                    // The form that scrolls is the page, not this one in it.
                    Form { PluginSettingsRows(store: store, entry: entry) }
                        .formStyle(.grouped)
                        .scrollDisabled(true)
                        .scrollContentBackground(.hidden)
                        // Out to the text around it: a grouped form has margins of its own.
                        .padding(.horizontal, -20)
                        .padding(.vertical, -10)
                }

                if !entry.lookedFor.isEmpty {
                    Divider()
                    LooksForRow(entry: entry)
                }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
        .loadsSettings(of: entry.hasSettings ? entry : nil, in: store)
    }
}

/// An account of the app's that a plugin uses. Signing in is on the Accounts page.
private struct PluginAccountRow: View {
    let account: PluginAccount
    let accounts: AccountStore
    let agents: AgentStore
    let showAccounts: () -> Void

    var body: some View {
        let use = accounts.use(with: agents.gitHub)
        HStack(spacing: 10) {
            IconView(.gitHub, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name).fontWeight(.medium)
                Text(use.text)
                    .font(.callout)
                    .foregroundStyle(use.isProblem ? .red : .secondary)
            }
            Spacer(minLength: 0)
            Button(use.needsSignIn ? "Sign In…" : "Show Account", action: showAccounts)
        }
        // Later changes are heard of without asking.
        .task { if accounts.gitHub == nil { await accounts.check() } }
    }
}

/// What a plugin has the app look for.
struct LooksForRow: View {
    let entry: PluginStore.Entry
    @State var isExpanded = true

    var body: some View {
        let lookedFor = entry.lookedFor
        DisclosureGroup("Looks For", isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(lookedFor.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(lookedFor[index].label)
                        Text(lookedFor[index].refusal ?? lookedFor[index].places)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
