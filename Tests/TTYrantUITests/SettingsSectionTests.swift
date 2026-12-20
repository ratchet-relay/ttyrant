import Testing
@testable import TTYrantUI

struct SettingsSectionTests {
    @Test func arrowsStepToTheNeighboringSection() {
        #expect(SettingsSection.general.stepped(by: 1) == .appAppearance)
        #expect(SettingsSection.agents.stepped(by: -1) == .shellAppearance)
    }

    @Test func steppingStopsAtEitherEnd() {
        #expect(SettingsSection.general.stepped(by: -1) == .general)
        #expect(SettingsSection.keybindings.stepped(by: 1) == .keybindings)
    }
}
