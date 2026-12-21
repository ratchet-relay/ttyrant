import SwiftUI
import TTYrantKit

/// What the Workspaces panel shows under each workspace.
struct WorkspacesPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    var body: some View {
        SettingsPage(section: .workspaces) {
            AppearanceProblems(problems: appearance.problems)
            workspaces
            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultWorkspaces)
        }
    }

    private var workspaces: some View {
        Section {
            Toggle("Show what is going on under each workspace", isOn: store.setting(\.workspaceSummary))
        } footer: {
            Text("Its tabs, where they work, and what its agents are doing.")
        }
    }
}
