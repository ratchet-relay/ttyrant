import SwiftUI

/// Where tickets come from. The menu only chooses whose settings show: every
/// plugin in it is on, and they are used side by side.
struct TicketingPane: View {
    let store: PluginStore

    @AppStorage("settings.ticketing.plugin") private var chosen = ""

    var body: some View {
        let sources = store.ticketSources
        let entry = sources.first { $0.id == chosen } ?? sources.first
        SettingsPage(section: .ticketing) {
            if let entry {
                Section {
                    Picker("Settings for", selection: Binding(get: { entry.id }, set: { chosen = $0 })) {
                        ForEach(sources) { Text($0.name).tag($0.id) }
                    }
                } footer: {
                    Text("Every plugin listed here is in use. Turn one on or off under Plugins.")
                }
                PluginSettingsRows(store: store, entry: entry).id(entry.id)
            } else {
                Section {
                    Text("No plugin for tickets is on.").foregroundStyle(.secondary)
                }
            }
        }
        .loadsSettings(of: entry, in: store)
    }
}

/// The page of a plugin whose settings are in no section of the app's.
struct PluginPane: View {
    let store: PluginStore
    let section: SettingsSection
    let id: String

    var body: some View {
        let entry = store.entries.first { $0.id == id }
        SettingsPage(section: section) {
            if let entry { PluginSettingsRows(store: store, entry: entry) }
        }
        .loadsSettings(of: entry, in: store)
    }
}
