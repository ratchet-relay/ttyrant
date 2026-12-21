import SwiftUI
import TTYrantKit

/// Settings for the app as a whole: for now, its updates.
struct GeneralPane: View {
    var updater = Updater.shared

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
            Section {
                LabeledContent("Version", value: updater.version)
                if let waiting = updater.waiting {
                    LabeledContent("TTYrant \(waiting) is available") {
                        Button("Install…") { updater.checkNow() }
                    }
                }
                // A development build shows the controls too, turned off, and
                // the footer says why.
                Group {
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
                .disabled(!updater.isRunning)
            } header: {
                Text("Updates")
            } footer: {
                Text(
                    updater.isRunning
                        ? "TTYrant checks once a day while it runs and tells you when a new version is out. An update installs when you quit, or at once if you ask."
                        : "This build does not update itself; only a released copy does.")
            }
        }
    }
}
