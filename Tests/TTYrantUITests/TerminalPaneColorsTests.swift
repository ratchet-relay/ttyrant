import AppKit
import SwiftTerm
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct TerminalPaneColorsTests {
    @Test func aTerminalsSelectionFollowsTheThemeAndTheUsersOwnColor() throws {
        var appearance = Appearance()
        let pane = TerminalPane(id: PaneID(), directory: "/tmp", appearance: appearance)
        defer { pane.terminate() }
        let terminal = try #require(pane.engine.view as? TerminalView)
        func colors() -> [String?] { [terminal.selectedTextBackgroundColor.hex, terminal.selectedTextForegroundColor.hex] }
        #expect(colors() == ["#515356", "#ffffff"])
        appearance.use(try #require(Theme.named("classic")))
        pane.apply(appearance)
        #expect(colors() == ["#b3d7ff", "#000000"])
        appearance.selection = "#334455"
        pane.apply(appearance)
        #expect(colors() == ["#334455", "#ffffff"])
    }
}
