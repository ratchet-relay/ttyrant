import SwiftUI
import TTYrantKit

/// Settings for the whole app that are not about its look.
struct GeneralPane: View {
    let store: AppearanceStore

    private var copiesOnSelect: Binding<Bool> {
        Binding(get: { store.appearance.copyOnSelect }, set: { copies in store.edit { $0.copyOnSelect = copies } })
    }

    var body: some View {
        SettingsPage(section: .general) {
            AppearanceProblems(problems: store.appearance.problems)

            Section {
                Toggle("Copy text as soon as it is selected", isOn: copiesOnSelect)
            } header: {
                Text("Selection")
            } footer: {
                Text("Selecting text in the terminal replaces what is on the clipboard.")
            }
        }
    }
}
