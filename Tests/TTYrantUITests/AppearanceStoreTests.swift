import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AppearanceStoreTests {
    /// A theme pick drops the colors the user had set by hand; trying a
    /// theme must not cost them those.
    @Test func aThemePickSetsTheUsersOwnColorsAsideAndTheyComeBack() {
        let store = AppearanceStore()
        store.edit {
            $0.foreground = "#d3d3d3"
            $0.cursor = "#e7e8ff"
            $0.selection = "#334455"
        }
        #expect(store.colorsSetAside == nil)

        store.use(Theme.named("nord")!)
        #expect(store.appearance.textHex == "#d8dee9")
        #expect(!store.appearance.overridesThemeColors)

        // A second pick has nothing of the user's to drop, and keeps what was set aside.
        store.use(Theme.named("dracula")!)
        #expect(store.colorsSetAside?.foreground == "#d3d3d3")

        store.putOwnColorsBack()
        #expect(store.appearance.theme.id == "dracula")
        #expect(store.appearance.textHex == "#d3d3d3")
        #expect(store.appearance.cursorHex == "#e7e8ff")
        #expect(store.appearance.selectionHex == "#334455")
        #expect(store.appearance.backgroundHex == "#282a36")
        #expect(store.colorsSetAside == nil)
    }

    @Test func aPickWithNoColorsOfTheUsersSetsNothingAside() {
        let store = AppearanceStore()
        store.use(Theme.named("nord")!)
        #expect(store.colorsSetAside == nil)
    }
}
