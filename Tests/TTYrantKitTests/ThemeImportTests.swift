import Foundation
import Testing
@testable import TTYrantKit

private func data(_ text: String) -> Data { Data(text.utf8) }

/// The colors here are those of the published themes, cut down to what is read.
@Suite struct VSCodeThemeTests {
    private func theme(_ text: String, files: [String: String] = [:]) throws -> Theme {
        try Theme(json: data(text), fileName: "file") { files[$0].map(data) }
    }

    @Test func eachColorGoesToItsPlace() throws {
        let theme = try theme(##"""
            {"name": "Catppuccin Mocha", "type": "dark", "colors": {
             "titleBar.activeBackground": "#11111b", "activityBar.background": "#222222", "sideBar.background": "#181825",
             "editor.background": "#1e1e2e", "editor.foreground": "#111111", "terminal.foreground": "#cdd6f4",
             "terminalCursor.foreground": "#f5e0dc", "terminal.selectionBackground": "#585b70",
             "terminal.ansiBlack": "#45475a", "terminal.ansiRed": "#f38ba8", "terminal.ansiBrightWhite": "#a6adc8"}}
            """##)
        #expect(theme.name == "Catppuccin Mocha" && theme.onlyHalf == .dark)
        let colors = theme.dark
        #expect(colors.appBorder == "#11111b" && colors.panelBackground == "#181825")
        #expect(colors.background == "#1e1e2e" && colors.foreground == "#cdd6f4")
        #expect(colors.cursor == "#f5e0dc" && colors.selection == "#585b70")
        #expect(colors.palette[0] == "#45475a" && colors.palette[1] == "#f38ba8" && colors.palette[15] == "#a6adc8")
        // Not in the file.
        #expect(colors.palette[2] == Theme.standard.dark.palette[2])
    }

    @Test func commentsAndTrailingCommasAreFine() throws {
        let theme = try theme("\u{feff}" + ##"""
            // Nord
            {"colors": { /* the editor */ "editor.background": "#2e3440", "editor.foreground": "#d8dee9", // text
              "sideBar.background": null, "editorLink.url": "http://example.com/*no*/",
            },}
            """##)
        #expect(theme.name == "file")
        #expect(theme.dark.background == "#2e3440" && theme.dark.panelBackground == "#2e3440")
        #expect(theme.dark.palette == Theme.standard.dark.palette)
    }

    @Test func seeThroughColorsAreMadeSolidOnWhatIsBehindThem() throws {
        let theme = try theme(##"""
            {"colors": {"editor.background": "#000", "editor.foreground": "#fff8", "terminal.background": "#ffffff80",
             "sideBar.background": "#ff000080", "titleBar.activeBackground": "#0000", "editor.selectionBackground": "#00000000"}}
            """##)
        #expect(theme.dark.background == "#000000")
        #expect(theme.dark.panelBackground == "#800000")
        // A title bar that cannot be told from the panels is no border.
        #expect(theme.dark.appBorder == ChromeShades(background: RGB(hex: "#800000")!).tab.hex)
        #expect(theme.dark.selection == "#000000")
    }

    /// Catppuccin Frappé Bordered: its terminal and title bar have the side bar's color.
    @Test func theCenterPanelsAndBorderAreThoseOfTheEditorSideBarAndLines() throws {
        let theme = try theme(##"""
            {"colors": {"editor.background": "#303446", "terminal.background": "#292c3c", "sideBar.background": "#292c3c",
             "titleBar.activeBackground": "#292c3c", "activityBar.background": "#303446", "sideBar.border": "#232634",
             "editor.foreground": "#c6d0f5", "focusBorder": "#ca9ee6b3", "button.background": "#111111"}}
            """##)
        #expect(theme.dark.background == "#303446" && theme.dark.panelBackground == "#292c3c")
        #expect(theme.dark.appBorder == "#232634")
        #expect(theme.dark.parts == [.accent: "#ca9ee6"])
    }

    @Test func aLineThatIsHiddenOrBrightIsNotTheBorder() throws {
        for line in ["#00000000", "#ffffff", "#181825"] {
            let theme = try theme(##"""
                {"colors": {"editor.background": "#1e1e2e", "editor.foreground": "#cdd6f4", "sideBar.background": "#181825",
                 "sideBar.border": "\##(line)", "titleBar.activeBackground": "#11111b", "focusBorder": "#00000000"}}
                """##)
            #expect(theme.dark.appBorder == "#11111b", "\(line)")
            #expect(theme.dark.parts.isEmpty)
        }
    }

    /// Tokyo Night Light says it is dark.
    @Test func theBackgroundSaysWhichHalfItIs() throws {
        let theme = try theme(##"{"type": "dark", "colors": {"editor.background": "#e6e7ed", "editor.foreground": "#343b59"}}"##)
        #expect(theme.onlyHalf == .light)
        #expect(theme.light.palette == Theme.standard.light.palette)
    }

    @Test func anIncludedFileIsUnderTheThemesOwnColors() throws {
        let files = [
            "dark_plus.json": #"{"include": "./base/dark_vs.json"}"#,
            "base/dark_vs.json": ##"{"colors": {"editor.background": "#1e1e1e", "editor.foreground": "#d4d4d4"}, }"##,
            "loop.json": #"{"include": "loop.json"}"#, "text.json": "text",
        ]
        let theme = try theme(##"{"include": "./dark_plus.json", "colors": {"editor.background": "#1f1f1f"}}"##, files: files)
        #expect(theme.dark.background == "#1f1f1f" && theme.dark.foreground == "#d4d4d4")
        for bad in ["gone.json", "../dark_plus.json", "loop.json", "text.json"] {
            #expect(throws: ThemeImportProblem.self, "\(bad)") { try self.theme(#"{"include": "\#(bad)"}"#, files: files) }
        }
    }

    @Test func anOldThemesEditorColorsAreRead() throws {
        let theme = try theme(##"""
            {"tokenColors": [{"settings": {"background": "#272822", "foreground": "#f8f8f2"}},
             {"scope": "comment", "settings": {"foreground": "#75715e"}}]}
            """##)
        #expect(theme.dark.background == "#272822" && theme.dark.foreground == "#f8f8f2")
    }

    /// In Catppuccin Frappé's colors; the rules are made up for the test.
    @Test func codeTakesItsColorsAndStylesFromTheRulesByScope() throws {
        let theme = try theme(##"""
            {"colors": {"editor.background": "#303446", "editor.foreground": "#c6d0f5"}, "tokenColors": [
             {"scope": ["comment", "punctuation.definition.comment"], "settings": {"foreground": "#949cbb", "fontStyle": "italic"}},
             {"scope": "string, constant.other.symbol", "settings": {"foreground": "#a6d189"}},
             {"scope": "keyword", "settings": {"foreground": "#ca9ee6", "fontStyle": "bold underline later"}},
             {"scope": "keyword.control", "settings": {"foreground": "#000000"}},
             {"scope": "constant.numeric", "settings": {"foreground": "#ef9f7680"}},
             {"scope": ["entity.name.function"], "settings": {"foreground": "#8caaee", "fontStyle": "italic"}},
             {"scope": "entity.name", "settings": {"fontStyle": ""}},
             {"scope": "variable", "settings": {"foreground": "#111111"}},
             {"scope": "variable", "settings": {"foreground": "#c6d0f5"}},
             {"scope": "variable.parameter", "settings": {"foreground": "#ea999c", "fontStyle": "strikethrough"}},
             {"scope": "source.css entity.name.type", "settings": {"foreground": "#ffffff"}},
             {"scope": "support.type", "settings": {"foreground": "#e5c890"}}]}
            """##)
        let colors = theme.dark
        #expect(colors.code[.comment] == "#949cbb" && colors.codeStyles[.comment] == .italic)
        #expect(colors.code[.string] == "#a6d189" && colors.codeStyles[.string] == nil)
        // The rule for the scope itself, before one for a scope under it; a word that is no style is passed over.
        #expect(colors.code[.keyword] == "#ca9ee6" && colors.codeStyles[.keyword] == [.bold, .underline])
        // Half see-through, on the background.
        #expect(colors.code[.number] == "#906a5e")
        // The closest rule that says anything of the style wins, and so does the later of two as close.
        #expect(colors.code[.command] == "#8caaee" && colors.codeStyles[.command] == .italic)
        #expect(colors.code[.variable] == "#c6d0f5")
        #expect(colors.code[.parameter] == "#ea999c" && colors.codeStyles[.parameter] == .strikethrough)
        // A rule for code inside other code is not one for the kind; the next scope of the kind is asked.
        #expect(colors.code[.typeName] == "#e5c890")
        // An option is a string without quotes to a grammar, where the theme has nothing closer.
        #expect(colors.code[.option] == "#a6d189")
        // A name in quotes has no scope, and keeps following the terminal's colors.
        #expect(colors.code[.quotedName] == nil)
        #expect(colors.codeColor(of: .quotedName) == colors.palette[6])
    }

    /// A keyword's color from `keyword` and italics for `storage.modifier` are a
    /// common pair: `static` is in italics there, and `if` is not.
    @Test func aStyleOfAnotherScopeIsNotTheKinds() throws {
        let theme = try theme(##"""
            {"colors": {"editor.background": "#000000", "editor.foreground": "#ffffff"}, "tokenColors": [
             {"scope": "keyword", "settings": {"foreground": "#ca9ee6"}},
             {"scope": "storage.modifier", "settings": {"fontStyle": "italic"}},
             {"scope": "entity.name.type", "settings": {"foreground": "#e5c890"}},
             {"scope": "storage.type", "settings": {"foreground": "#111111", "fontStyle": "italic"}},
             {"scope": "comment.line", "settings": {"fontStyle": "italic"}},
             {"scope": "support.function", "settings": {"foreground": "#8caaee", "fontStyle": "bold"}}]}
            """##)
        let colors = theme.dark
        #expect(colors.code[.keyword] == "#ca9ee6" && colors.codeStyles[.keyword] == nil)
        #expect(colors.code[.typeName] == "#e5c890" && colors.codeStyles[.typeName] == nil)
        // A later scope of the kind is asked only when the theme has nothing for those before it.
        #expect(colors.code[.comment] == nil && colors.codeStyles[.comment] == .italic)
        #expect(colors.code[.command] == "#8caaee" && colors.codeStyles[.command] == .bold)
    }

    @Test func anIncludedFilesRulesForCodeAreUnderTheThemesOwn() throws {
        let files = ["base.json": ##"""
            {"tokenColors": [{"scope": "comment", "settings": {"foreground": "#111111", "fontStyle": "italic"}},
             {"scope": "string", "settings": {"foreground": "#222222"}}]}
            """##]
        let theme = try theme(##"""
            {"include": "./base.json", "colors": {"editor.background": "#000000", "editor.foreground": "#ffffff"},
             "tokenColors": [{"scope": "comment", "settings": {"foreground": "#333333"}}]}
            """##, files: files)
        #expect(theme.dark.code == [.comment: "#333333", .string: "#222222", .option: "#222222"])
        #expect(theme.dark.codeStyles == [.comment: .italic])
    }

    @Test func aThemeWithoutTheColorsItNeedsSaysWhy() {
        for (text, reason) in [
            (##"{"colors": {"editor.foreground": "#ffffff"}}"##, "It has no background color."),
            (##"{"colors": {"editor.background": "#ffffff"}}"##, "It has no text color."),
            ("{", "It is not a JSON object."),
        ] {
            #expect(throws: ThemeImportProblem(message: reason)) { try self.theme(text) }
        }
    }

    @Test func aThemeOfOurOwnIsStillRead() throws {
        let nord = try #require(Theme.builtIn("nord"))
        #expect(try Theme(json: nord.exported(), fileName: "file") == nord.copy(id: "", name: "Nord"))
    }

    @Test func anExtensionHasEachOfItsThemes() throws {
        let files = [
            "extension/package.json": #"""
                {"contributes": {"themes": [{"label": "%dark%", "path": "./themes/dark.json"}, {"path": "themes/light.json"},
                 {"label": "Old", "path": "./themes/old.tmTheme"}, {"label": "Out", "path": "../../out.json"}]}}
                """#,
            "extension/package.nls.json": #"{"dark": "Sea Dark"}"#,
            "extension/themes/dark.json": ##"{"name": "x", "include": "../base.json", "colors": {"editor.background": "#101010"}}"##,
            "extension/themes/light.json": ##"{"include": "../base.json", "colors": {"editor.background": "#f0f0f0"}}"##,
            "extension/base.json": ##"{"colors": {"foreground": "#777777"}}"##,
            "extension/themes/old.tmTheme": "<plist/>",
        ]
        let themes = try VSCodeExtension { files[$0].map(data) }.themes
        #expect(themes.map(\.name) == ["Sea Dark", "light", "Old", "Out"])
        #expect(try themes[0].theme.get().name == "Sea Dark")
        #expect(try themes[0].theme.get().onlyHalf == .dark && themes[1].theme.get().onlyHalf == .light)
        for entry in themes.suffix(2) { #expect(throws: ThemeImportProblem.self) { try entry.theme.get() } }

        for manifest in [nil, "no", "{}", #"{"contributes": {"themes": []}}"#] {
            #expect(throws: ThemeImportProblem.self) { try VSCodeExtension { _ in manifest.map(data) } }
        }
    }
}

@Suite struct ITermColorsTests {
    private func color(_ red: Double, _ green: Double, _ blue: Double, space: String? = nil) -> [String: Any] {
        var entry: [String: Any] = ["Red Component": red, "Green Component": green, "Blue Component": blue]
        entry["Color Space"] = space
        return entry
    }

    private func theme(_ colors: [String: Any]) throws -> Theme {
        try Theme(iTermColors: PropertyListSerialization.data(fromPropertyList: colors, format: .xml, options: 0), fileName: "Sea")
    }

    /// The numbers of gruvbox-contrib's preset, whose background is #282828.
    @Test(arguments: ["Calibrated", nil])
    func calibratedColorsAreTheOnesTheirAuthorMeant(space: String?) throws {
        let background = color(0.11759774386882782, 0.11759573221206665, 0.11759927868843079, space: space)
        let theme = try theme(["Background Color": background, "Foreground Color": color(1, 1, 1, space: space)])
        #expect(theme.name == "Sea" && theme.onlyHalf == .dark)
        #expect(theme.dark.background == "#282828" && theme.dark.foreground == "#ffffff")
        #expect(theme.dark.panelBackground == "#282828")
        #expect(theme.dark.palette == Theme.standard.dark.palette)
        // A preset has no colors for code, which keeps following the sixteen.
        #expect(theme.dark.code.isEmpty && theme.dark.codeStyles.isEmpty)
        #expect(theme.dark.codeColor(of: .string) == theme.dark.palette[2])
    }

    @Test func otherColorSpacesAreRead() throws {
        let theme = try theme([
            "Background Color": color(1, 1, 1, space: "sRGB"), "Foreground Color": color(0.2, 0.4, 0.6, space: "sRGB"),
            "Cursor Color": color(1, 0, 0, space: "P3"), "Selection Color": color(0, 0, 1, space: "sRGB"),
            "Ansi 0 Color": color(0, 0, 0, space: "sRGB"), "Ansi 15 Color": color(0, 1, 0, space: "sRGB"),
        ])
        #expect(theme.onlyHalf == .light)
        #expect(theme.light.foreground == "#336699" && theme.light.cursor == "#ff0000" && theme.light.selection == "#0000ff")
        #expect(theme.light.palette[0] == "#000000" && theme.light.palette[15] == "#00ff00")
        #expect(theme.light.palette[1] == Theme.standard.light.palette[1])
    }

    @Test func aPresetWithColorsForEachModeFillsBothHalves() throws {
        let (black, white) = (color(0, 0, 0, space: "sRGB"), color(1, 1, 1, space: "sRGB"))
        let theme = try theme([
            "Background Color": black, "Foreground Color": white,
            "Background Color (Dark)": black, "Foreground Color (Dark)": white,
            "Background Color (Light)": white, "Foreground Color (Light)": black,
        ])
        #expect(theme.onlyHalf == nil)
        #expect(theme.dark.background == "#000000" && theme.light.background == "#ffffff")
    }

    @Test func aFileThatIsNoPresetSaysWhy() {
        #expect(throws: ThemeImportProblem.self) { try Theme(iTermColors: data("no"), fileName: "Sea") }
        #expect(throws: ThemeImportProblem(message: "It has no background color.")) { try self.theme(["Ansi 0 Color": 1]) }
    }
}
