import SwiftUI
import TTYrantKit

/// What the side panels show and how, one section a panel.
struct PanelsPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    /// A binding to one of the settings, saved as it changes.
    private func setting<Value>(_ path: WritableKeyPath<Appearance, Value>) -> Binding<Value> {
        Binding(get: { store.appearance[keyPath: path] }, set: { value in store.edit { $0[keyPath: path] = value } })
    }

    private var marksClear: Binding<Bool> {
        Binding(
            get: { appearance.agentClearPercent > 0 },
            set: { on in store.edit { $0.agentClearPercent = on ? Appearance.defaultAgentClearPercent : 0 } })
    }

    /// A color well for one of the usage colors.
    private func usageWell(_ name: String, _ path: WritableKeyPath<UsageColors, RGB>) -> some View {
        let shown = appearance.agentUsageColors[keyPath: path].hex
        return ColorPicker(
            selection: Binding(
                get: { Color(nsColor: NSColor(hex: shown) ?? .gray) },
                set: { picked in
                    // The well reports its color back as it opens; that is not a choice.
                    guard let hex = NSColor(picked).hex, hex != shown, let rgb = RGB(hex: hex) else { return }
                    store.edit { $0.agentUsageColors[keyPath: path] = rgb }
                }),
            supportsOpacity: false
        ) { Text(name) }
        .help(name)
    }

    var body: some View {
        SettingsPage(section: .panels) {
            AppearanceProblems(problems: appearance.problems)
            diff
            git
            agents
            workspaces
            connections
            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultPanels)
        }
    }

    private var diff: some View {
        Section {
            Picker("Font", selection: setting(\.diffFontFamily)) {
                ForEach(Appearance.monospacedFamilies, id: \.self) { name in
                    Text(name).tag(name)
                }
                if !Appearance.monospacedFamilies.contains(appearance.diffFontFamily) {
                    Text("\(appearance.diffFontFamily) (not monospaced or not installed)")
                        .tag(appearance.diffFontFamily)
                }
            }
            LabeledContent("Size") {
                Stepper(value: setting(\.diffFontSize), in: Appearance.diffFontSizeRange, step: 1) {
                    Text("\(appearance.diffFontSize.formatted()) pt").monospacedDigit()
                }
            }
            Toggle("Color code by its language", isOn: setting(\.diffColorsSyntax))
            Toggle("Wrap long lines", isOn: setting(\.diffWraps))
            Toggle("Ignore changes to whitespace", isOn: setting(\.diffIgnoresWhitespace))
            LabeledContent("Lines around each change") {
                Stepper(value: setting(\.diffContextLines), in: Appearance.diffContextLinesRange) {
                    Text("\(appearance.diffContextLines)").monospacedDigit()
                }
            }
        } header: {
            Text("Diff")
        } footer: {
            Text("Code is colored from the theme. A line that does not wrap runs on, to be scrolled to.")
        }
    }

    private var git: some View {
        Section {
            Toggle("List untracked files", isOn: setting(\.gitShowsUntracked))
            Toggle("Ask before discarding changes", isOn: setting(\.gitConfirmsDiscard))
            Toggle("Check the commit message's line lengths", isOn: setting(\.gitMessageGuide))
        } header: {
            Text("Git")
        } footer: {
            Text("Discarded changes to tracked files can't be undone; untracked files go to the Trash. The check holds the summary to \(Appearance.commitSubjectLength) characters and the body's lines to \(Appearance.commitBodyLength).")
        }
    }

    private var agents: some View {
        Section {
            LabeledContent("Lines of activity") {
                Stepper(value: setting(\.agentActivityLines), in: Appearance.agentActivityLinesRange) {
                    Text("\(appearance.agentActivityLines)").monospacedDigit()
                }
            }
            Toggle("Show how many turns are left to review", isOn: setting(\.agentShowsReviewCount))
            Toggle("Submit review comments when sending them to Claude", isOn: setting(\.agentSubmitsReview))
            Toggle("Mark an agent that is due a /clear", isOn: marksClear)
            if appearance.agentClearPercent > 0 {
                Picker("Go by", selection: setting(\.agentClearByTokens)) {
                    Text("Share of the window").tag(false)
                    Text("Tokens held").tag(true)
                }
                if appearance.agentClearByTokens {
                    LabeledContent("When its context holds") {
                        Stepper(value: setting(\.agentClearTokens), in: Appearance.agentClearTokensRange, step: 10_000) {
                            Text("\(appearance.agentClearTokens / 1000)k tokens").monospacedDigit()
                        }
                    }
                } else {
                    LabeledContent("When its context is") {
                        Stepper(value: setting(\.agentClearPercent), in: Appearance.agentClearPercentRange, step: 5) {
                            Text("\(Int(appearance.agentClearPercent))% full").monospacedDigit()
                        }
                    }
                }
                Toggle("Show each agent's usage as a bar", isOn: setting(\.agentUsageBar))
                Toggle("Draw the selected agent's usage around the terminals", isOn: setting(\.agentUsageBorder))
                if appearance.agentUsageBorder {
                    LabeledContent("Line width") {
                        Stepper(value: setting(\.agentUsageBorderWidth), in: Appearance.agentUsageBorderWidthRange, step: 0.25) {
                            // Always two decimals, in a set width: the buttons stay put.
                            Text(String(format: "%.2f pt", appearance.agentUsageBorderWidth))
                                .monospacedDigit()
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }
                if appearance.agentUsageBar || appearance.agentUsageBorder {
                    LabeledContent("Usage colors") {
                        HStack(spacing: 10) {
                            usageWell("With room", \.start)
                            usageWell("Halfway", \.middle)
                            usageWell("At the mark", \.full)
                        }
                    }
                }
            }
        } header: {
            Text("Agents")
        } footer: {
            Text("A session near the end of its context works worse and costs more. The mark is a hint; nothing is cleared for you. A count of tokens means the same on every window size.")
        }
    }

    private var workspaces: some View {
        Section {
            Toggle("Show what is going on under each workspace", isOn: setting(\.workspaceSummary))
        } header: {
            Text("Workspaces")
        } footer: {
            Text("Its tabs, where they work, and what its agents are doing.")
        }
    }

    private var connections: some View {
        Section {
            Toggle("Open the connection's own database", isOn: setting(\.connectionsOpenCurrentDatabase))
            Toggle("List system schemas", isOn: setting(\.connectionsShowSystemSchemas))
        } header: {
            Text("Connections")
        } footer: {
            Text("Turning a connection on lists its server's databases. System schemas are the server's own, such as pg_catalog.")
        }
    }
}
