import Testing
@testable import TTYrantUI

struct SettingsSectionTests {
    @Test func arrowsStepToTheNeighboringSection() {
        #expect(SettingsSection.general.stepped(by: 1) == .accounts)
        #expect(SettingsSection.workspaces.stepped(by: -1) == .terminal)
        #expect(SettingsSection.agents.stepped(by: 1) == .databases)
    }

    @Test func steppingStopsAtEitherEnd() {
        #expect(SettingsSection.general.stepped(by: -1) == .general)
        #expect(SettingsSection.keybindings.stepped(by: 1) == .keybindings)
    }

    @Test func eachPanelHasItsOwnPageInTheDecidedOrder() {
        #expect(SettingsSection.allCases.map(\.title) == [
            "General", "Accounts", "Appearance", "Terminal", "Workspaces", "Git", "Agents", "Databases",
            "Ticketing", "Plugins", "Keyboard Shortcuts",
        ])
    }
}
