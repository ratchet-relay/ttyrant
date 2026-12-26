import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ChromeShadesTests {
    @Test func theStandardBackgroundKeepsTheOldBarColors() throws {
        let shades = ChromeShades(background: try #require(RGB(hex: Theme.standard.dark.background)))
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
        for theme in Theme.builtIns {
            for half in [theme.dark, theme.light] {
                let shades = ChromeShades(background: try #require(RGB(hex: half.panelBackground)))
                #expect(shades.bar != shades.tab, "\(theme.id)")
            }
        }
    }
}
