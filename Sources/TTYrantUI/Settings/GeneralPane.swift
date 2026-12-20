import SwiftUI
import TTYrantKit

/// Settings for the whole app that are not about its look: updates and selection.
struct GeneralPane: View {
    let store: AppearanceStore
    var updater = Updater.shared

    private var copiesOnSelect: Binding<Bool> {
        Binding(get: { store.appearance.copyOnSelect }, set: { copies in store.edit { $0.copyOnSelect = copies } })
    }

    private var checks: Binding<Bool> {
        Binding(get: { updater.checksAutomatically }, set: { updater.setChecksAutomatically($0) })
    }

    private var installs: Binding<Bool> {
        Binding(get: { updater.installsAutomatically }, set: { updater.setInstallsAutomatically($0) })
    }

    private var lastCheck: String {
        guard let date = updater.lastCheck else { return "Never" }
        return date.formatted(.relative(presentation: .named))
    }

    var body: some View {
        SettingsPage(section: .general) {
            AppearanceProblems(problems: store.appearance.problems)

            Section {
                LabeledContent("Version", value: updater.version)
                if updater.isRunning {
                    if let waiting = updater.waiting {
                        LabeledContent("TTYrant \(waiting) is available") {
                            Button("Install…") { updater.checkNow() }
                        }
                    }
                    Toggle("Check for updates automatically", isOn: checks)
                    Toggle("Download and install updates automatically", isOn: installs)
                        .disabled(!updater.checksAutomatically)
                    LabeledContent("Last checked") {
                        HStack {
                            Text(lastCheck)
                            Button("Check Now") { updater.checkNow() }
                                .disabled(!updater.canCheck)
                        }
                    }
                }
            } header: {
                Text("Updates")
            } footer: {
                Text(
                    updater.isRunning
                        ? "TTYrant checks once a day while it runs and tells you when a new version is out. An update installs when you quit, or at once if you ask."
                        : "This build does not update itself; only a released copy does.")
            }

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
