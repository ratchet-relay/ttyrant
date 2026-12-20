import Testing
@testable import TTYrantUI

struct SettingsSectionTests {
    @Test func arrowsStepToTheNeighboringSection() {
        #expect(SettingsSection.general.stepped(by: 1) == .appearance)
        #expect(SettingsSection.panels.stepped(by: -1) == .terminal)
    }

    @Test func steppingStopsAtEitherEnd() {
        #expect(SettingsSection.general.stepped(by: -1) == .general)
        #expect(SettingsSection.keybindings.stepped(by: 1) == .keybindings)
    }
}
