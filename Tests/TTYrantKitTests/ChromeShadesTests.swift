import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ChromeShadesTests {
    @Test func theStandardBackgroundKeepsTheOldBarColors() throws {
        let shades = ChromeShades(background: try #require(RGB(hex: Theme.standard.background)))
        // The bars were #1e1f22 and #35363a before they followed the theme.
        #expect(shades.bar.hex == "#1e2024")
        #expect(shades.tab.hex == "#35373a")
    }

    @Test func theShadesFollowTheBackground() throws {
        let black = ChromeShades(background: RGB(red: 0, green: 0, blue: 0))
        #expect(black.bar == RGB(red: 8, green: 8, blue: 8))
        #expect(black.tab == RGB(red: 33, green: 33, blue: 33))
        // A light background gets darker shades, and dark text on them.
        let white = ChromeShades(background: RGB(red: 255, green: 255, blue: 255))
        #expect(white.isLight)
        #expect(!black.isLight)
        #expect(white.bar == RGB(red: 247, green: 247, blue: 247))
        #expect(white.tab == RGB(red: 232, green: 232, blue: 232))
        for theme in Theme.all {
            let shades = ChromeShades(background: try #require(RGB(hex: theme.background)))
            #expect(shades.bar != shades.tab, "\(theme.id)")
        }
    }
}

@Suite struct LightThemeTests {
    @Test func lightThemesAreTheOnesWithALightBackground() {
        let light = Theme.all.filter(\.isLight).map(\.id)
        #expect(light == ["soft-light", "classic-light", "solarized-light"])
        #expect(!Theme.standard.isLight)
        #expect(Set(Theme.all.map(\.id)).count == Theme.all.count)
    }

    @Test func matchingTheSystemPicksTheLightThemeInLightMode() throws {
        var appearance = Appearance(json: Data(#"{"colors": {"theme": "nord", "matchSystem": true}}"#.utf8))
        #expect(appearance.problems.isEmpty)
        #expect(appearance.theme.id == "nord")
        appearance.systemIsDark = false
        #expect(appearance.theme == .softLight)
        appearance.useLight(try #require(Theme.named("solarized-light")))
        #expect(appearance.theme.id == "solarized-light")
        appearance.matchesSystem = false
        #expect(appearance.theme.id == "nord")

        let saved = Appearance(json: appearance.encoded())
        #expect(saved.lightThemeID == "solarized-light")
        #expect(!saved.matchesSystem)
        #expect(Appearance(json: Data(#"{"colors": {"lightTheme": "nord"}}"#.utf8)).problems.count == 1)
    }

    @Test func theFilesOwnColorsAreForDarkThemesOnly() throws {
        var appearance = Appearance(
            json: Data(##"{"colors": {"foreground": "#ffffff", "cursor": "#ff9f0a", "selection": "#334455", "matchSystem": true}}"##.utf8))
        #expect(appearance.textHex == "#ffffff")
        #expect(appearance.cursorHex == "#ff9f0a")
        #expect(appearance.selectionHex == "#334455")
        appearance.systemIsDark = false
        #expect(appearance.textHex == Theme.softLight.foreground)
        #expect(appearance.cursorHex == nil)
        #expect(appearance.selectionHex == "#cbcbc9")

        // Picking a light theme leaves them for the dark one; a dark pick drops them.
        appearance.matchesSystem = false
        appearance.use(try #require(Theme.named("classic-light")))
        #expect(appearance.foreground == "#ffffff")
        appearance.use(.standard)
        #expect(appearance.foreground == nil)
    }
}
