import PluginHost
import SwiftUI

/// Every plugin with its version, its switch and how it is doing.
struct PluginsPane: View {
    let store: PluginStore
    let openFile: (URL) -> Void

    var body: some View {
        SettingsPage(section: .plugins) {
            if store.entries.isEmpty {
                Section {
                    Text("There are no plugins.").foregroundStyle(.secondary)
                }
            }
            ForEach(store.entries) { entry in
                Section { rows(entry) }
            }
        }
    }

    @ViewBuilder private func rows(_ entry: PluginStore.Entry) -> some View {
        Toggle(isOn: Binding(get: { entry.isOn && entry.supervisor != nil }, set: { store.turn(entry, on: $0) })) {
            Text(entry.name)
            if let version = entry.version { Text("Version \(version)") }
        }
        .disabled(entry.supervisor == nil)

        LabeledContent("Status") {
            Text(entry.statusText)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }

        if !entry.lookedFor.isEmpty { LooksForRow(entry: entry) }

        if let supervisor = entry.supervisor {
            HStack {
                Spacer()
                if entry.canRestart { Button("Restart") { supervisor.restart() } }
                Button("Show Log") {
                    Task {
                        await supervisor.log.prepareToShow()
                        openFile(supervisor.log.url)
                    }
                }
            }
        }
    }
}

/// What a plugin has the app look for, folded until it is asked for.
struct LooksForRow: View {
    let entry: PluginStore.Entry
    @State var isExpanded = false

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
            // Without it the form puts what is narrower than the row at its right end.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
