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
        let white = ChromeShades(background: RGB(red: 255, green: 255, blue: 255))
        #expect(white.bar == white.tab)
        for theme in Theme.all {
            let shades = ChromeShades(background: try #require(RGB(hex: theme.background)))
            #expect(shades.bar != shades.tab, "\(theme.id)")
        }
    }
}
