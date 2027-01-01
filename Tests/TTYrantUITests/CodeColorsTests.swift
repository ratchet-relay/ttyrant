import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct CodeColorsTests {
    private func appearance(_ theme: Theme, isDark: Bool) -> Appearance {
        var appearance = Appearance()
        appearance.systemIsDark = isDark
        var library = ThemeLibrary()
        library.set(theme)
        appearance.use(theme)
        appearance.takeTheme(from: library)
        return appearance
    }

    /// A diff page takes its code colors from the terminal's, which are
    /// made for another background when only one of the two is light.
    @Test(arguments: [true, false]) func codeReadsOnPanelsUnlikeTheTerminal(isDark: Bool) throws {
        _ = NSApplication.shared
        for shipped in Theme.builtIns {
            var theme = shipped
            let half: WritableKeyPath<Theme, Theme.Colors> = isDark ? \.dark : \.light
            theme[keyPath: half].panelBackground = isDark ? shipped.light.background : shipped.dark.background
            let appearance = appearance(theme, isDark: isDark)
            let panel = appearance.colors.background(of: .panel)
            #expect(panel.isLight == isDark)
            let colors = CodeColors(appearance, on: .panel)
            for color in [colors.keyword, colors.typeName, colors.string, colors.number, colors.comment] {
                let rgb = try #require(NSColor(color).hex.flatMap(RGB.init(hex:)))
                #expect(rgb.contrast(with: panel) >= 3, "\(theme.name) \(rgb.hex)")
            }
        }
    }

    /// A color and a style the theme gives code are those of the editors and the diffs alike.
    @Test func aThemesCodeColorsAndStylesAreUsedByTheEditorAndTheDiffs() {
        var theme = Theme.standard.copy(id: "sea", name: "Sea")
        theme.dark.code = [.keyword: "#ca9ee6", .command: "#8caaee"]
        theme.dark.codeStyles = [.comment: .italic]
        let appearance = appearance(theme, isDark: true)
        let (editor, diffs) = (EditorColors(appearance), CodeColors(appearance))
        #expect(editor.keyword.hex == "#ca9ee6" && editor.command.hex == "#8caaee")
        #expect(NSColor(diffs.keyword).hex == "#ca9ee6" && NSColor(diffs.color(.command)).hex == "#8caaee")
        #expect(editor.styles == [.comment: .italic] && diffs.styles == editor.styles)
        // The rest follow the sixteen, the same one in both.
        for kind in CodeToken.Kind.allCases {
            #expect(editor.color(kind).hex == NSColor(diffs.color(kind)).hex, "\(kind)")
            #expect(NSColor(CodeColors(editor).color(kind)).hex == editor.color(kind).hex)
        }
        #expect(editor.string.hex == appearance.ansiHexes[2] && editor.typeName.hex == appearance.ansiHexes[14])
    }

    /// Some themes have comments as dark as the panel. A dialog hides nothing of what will run.
    @Test(arguments: [true, false]) func codeThatWillRunIsNeverHardToSee(isDark: Bool) throws {
        for theme in Theme.builtIns {
            let colors = appearance(theme, isDark: isDark).colors
            let (panel, code) = (colors.background(of: .panel), CodeColors(colors, on: .panel, contrast: 4.5))
            for kind in CodeToken.Kind.allCases {
                let rgb = try #require(NSColor(code.color(kind)).hex.flatMap(RGB.init(hex:)))
                #expect(rgb.contrast(with: panel) >= 4.5, "\(theme.name) \(kind) \(rgb.hex)")
            }
        }
    }

    /// A theme's own colors stay as they are where they belong.
    @Test(arguments: [true, false]) func codeKeepsTheThemesColorsOnPanelsLikeTheTerminal(isDark: Bool) {
        for theme in Theme.builtIns {
            let appearance = appearance(theme, isDark: isDark)
            #expect(CodeColors(appearance, on: .panel) == CodeColors(appearance))
            #expect(NSColor(CodeColors(appearance, on: .panel).comment).hex == appearance.ansiHexes[8])
        }
    }
}
