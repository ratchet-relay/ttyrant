import SwiftUI
import TTYrantKit

/// What the Agents panel shows of each agent, and when it marks one due a /clear.
struct AgentsPane: View {
    let store: AppearanceStore
    let agents: AgentStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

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
        SettingsPage(section: .agents) {
            AppearanceProblems(problems: appearance.problems)
            activity
            context
            pullRequests
            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultAgents)
        }
    }

    private var activity: some View {
        Section("Activity and Review") {
            LabeledContent("Lines of activity") {
                Stepper(value: store.setting(\.agentActivityLines), in: Appearance.agentActivityLinesRange) {
                    Text("\(appearance.agentActivityLines)").monospacedDigit()
                }
            }
            Toggle("Show how many turns are left to review", isOn: store.setting(\.agentShowsReviewCount))
            Toggle("Submit review comments when sending them to Claude", isOn: store.setting(\.agentSubmitsReview))
        }
    }

    private var gitHubStanding: String {
        switch agents.gitHub {
        case nil: "Checking…"
        case .missing: "Not found"
        case .signedOut: "Found, not signed in"
        case .ready: "Found and signed in"
        case .unreachable: "Found, but GitHub could not be reached"
        }
    }

    private var pullRequests: some View {
        Section {
            LabeledContent("GitHub CLI") {
                HStack(spacing: 10) {
                    Text(agents.isCheckingGitHub ? "Checking…" : gitHubStanding)
                    Button("Check Again") { agents.checkGitHub() }
                        .disabled(agents.isCheckingGitHub)
                }
            }
            if let command = agents.gitHub?.remedy {
                LabeledContent(agents.gitHub == .missing ? "To install it, run" : "To sign in, run") {
                    CopyableCommand(command: command)
                }
            }
            Toggle("Tell Claude what happens to the pull requests it opened", isOn: store.setting(\.agentTellsPullRequestNews))
        } header: {
            Text("Pull Requests")
        } footer: {
            Text("An agent's pull requests are looked up with the GitHub CLI, signed in to github.com. Without it, they are not shown.\n\nWhen told, an idle session is woken once each time a pull request it opened is merged, closed, fails its checks or is taken out of the merge queue. Each time uses tokens. It needs Claude Code 2.1.335 or later, and works for sessions started after this version of TTYrant was installed, from the end of their next turn.")
        }
    }

    private var context: some View {
        Section {
            Toggle("Mark an agent that is due a /clear", isOn: marksClear)
            if appearance.agentClearPercent > 0 {
                Picker("Go by", selection: store.setting(\.agentClearByTokens)) {
                    Text("Share of the window").tag(false)
                    Text("Tokens held").tag(true)
                }
                if appearance.agentClearByTokens {
                    LabeledContent("When its context holds") {
                        Stepper(value: store.setting(\.agentClearTokens), in: Appearance.agentClearTokensRange, step: 10_000) {
                            Text("\(appearance.agentClearTokens / 1000)k tokens").monospacedDigit()
                        }
                    }
                } else {
                    LabeledContent("When its context is") {
                        Stepper(value: store.setting(\.agentClearPercent), in: Appearance.agentClearPercentRange, step: 5) {
                            Text("\(Int(appearance.agentClearPercent))% full").monospacedDigit()
                        }
                    }
                }
                Toggle("Show each agent's usage as a bar", isOn: store.setting(\.agentUsageBar))
                Toggle("Draw the selected agent's usage around the terminals", isOn: store.setting(\.agentUsageBorder))
                if appearance.agentUsageBorder {
                    LabeledContent("Line width") {
                        Stepper(value: store.setting(\.agentUsageBorderWidth), in: Appearance.agentUsageBorderWidthRange, step: 0.25) {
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
            Text("Context")
        } footer: {
            Text("A session near the end of its context works worse and costs more. The mark is a hint; nothing is cleared for you. A count of tokens means the same on every window size.")
        }
    }
}
