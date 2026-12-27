import SwiftUI
import TTYrantKit

/// Settings for the app as a whole: its updates, how its tabs work, and the font of its own text.
struct GeneralPane: View {
    let store: AppearanceStore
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
            Section {
                Toggle(
                    "Return to the last used tab when closing a tab", isOn: store.setting(\.closingReturnsToLastTab))
            } header: {
                Text("Tabs")
            } footer: {
                Text(
                    "It may be in another workspace of the same window. When this is off, closing a tab goes back to the one it was opened from, or to the tab beside it if you have switched tabs since.")
            }
            Section {
                SettingRow(title: "Font") {
                    FontFamilyPicker(system: "System", families: { Appearance.allFamilies }, family: store.setting(\.appFontFamily))
                        .fixedSize()
                        .accessibilityLabel("Font")
                }
                SettingRow(title: "Size") {
                    Stepper("Size", value: store.setting(\.appFontSize), in: Appearance.appFontSizeRange, step: 1).labelsHidden()
                    Text("\(store.appearance.appFontSize.formatted()) pt").monospacedDigit()
                }
            } header: {
                Text("App font")
            } footer: {
                Text("For tab titles, panels and the status bar. The terminals' font is on the Terminal page.")
            }
        }
    }
}
