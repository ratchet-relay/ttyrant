import Foundation
import Testing

@testable import TTYrantKit

@Suite struct KeybindingEditingTests {
    private func chord(_ text: String) -> KeyChord { KeyChord(text)! }

    /// What a save followed by a load gives back.
    private func reloaded(_ bindings: Keybindings) -> Keybindings {
        Keybindings(userJSON: bindings.encoded())
    }

    @Test func everyActionIsListedOnceInTheGroups() {
        let listed = ActionID.groups.flatMap(\.actions)
        #expect(listed.count == ActionID.allCases.count)
        #expect(Set(listed) == Set(ActionID.allCases))
    }

    @Test func settingsOpenOnCommandComma() {
        #expect(Keybindings().bindings[chord("cmd+,")] == .action(.openSettings))
    }

    @Test func untouchedBindingsEncodeAsAnEmptyObject() {
        #expect(String(decoding: Keybindings().encoded(), as: UTF8.self) == "{\n\n}\n")
    }

    @Test func aNewChordReplacesTheDefaultOne() {
        var bindings = Keybindings()
        bindings.setChord(chord("ctrl+l"), for: .clear)
        #expect(bindings.chords(for: .clear) == [chord("ctrl+l")])
        #expect(bindings.bindings[chord("cmd+k")] == nil)
        #expect(bindings.userEntries == [chord("cmd+k"): .unbind, chord("ctrl+l"): .bind(.action(.clear))])
        #expect(!bindings.isDefault(.clear))
        #expect(reloaded(bindings) == bindings)
    }

    @Test func aChordIsTakenFromTheActionThatHadIt() {
        var bindings = Keybindings()
        bindings.setChord(chord("cmd+t"), for: .newWindow)
        #expect(bindings.chord(for: .newWindow) == chord("cmd+t"))
        #expect(bindings.chord(for: .newTab) == nil)
        #expect(reloaded(bindings) == bindings)
    }

    @Test func clearingLeavesTheActionWithNoChord() {
        var bindings = Keybindings()
        bindings.setChord(nil, for: .quit)
        #expect(bindings.chords(for: .quit).isEmpty)
        #expect(bindings.userEntries == [chord("cmd+q"): .unbind])
    }

    @Test func settingTheDefaultChordAgainLeavesNothingInTheFile() {
        var bindings = Keybindings()
        bindings.setChord(chord("ctrl+l"), for: .clear)
        bindings.setChord(chord("cmd+k"), for: .clear)
        #expect(bindings.userEntries.isEmpty)
        #expect(bindings.isDefault(.clear))
    }

    @Test func resetTakesTheDefaultChordBack() {
        var bindings = Keybindings()
        bindings.setChord(chord("cmd+t"), for: .newWindow)
        bindings.reset(.newTab)
        #expect(bindings.chord(for: .newTab) == chord("cmd+t"))
        #expect(bindings.chord(for: .newWindow) == nil)
        bindings.reset(.newWindow)
        #expect(bindings == Keybindings())
    }

    @Test func textShortcutsAreAddedListedAndRemoved() {
        var bindings = Keybindings()
        bindings.setSendText("ls -la\n", for: chord("cmd+shift+l"))
        bindings.setSendText("git status\n", for: chord("cmd+k"))
        #expect(bindings.sendBindings.map(\.text) == ["git status\n", "ls -la\n"])
        #expect(bindings.chord(for: .clear) == nil)
        #expect(reloaded(bindings) == bindings)

        bindings.removeBinding(chord("cmd+shift+l"))
        bindings.removeBinding(chord("cmd+k"))
        #expect(bindings.sendBindings.isEmpty)
        // The chord was a default one, so removing the text leaves it unbound.
        #expect(bindings.userEntries == [chord("cmd+k"): .unbind])

        bindings.resetAll()
        #expect(bindings == Keybindings())
    }

    @Test func chordsAreDrawnTheWayMenusDrawThem() {
        #expect(chord("cmd+shift+d").displayString == "⇧⌘D")
        #expect(chord("ctrl+opt+enter").displayString == "⌃⌥↩")
        #expect(chord("f5").displayString == "F5")
    }

    @Test func onlyChordsThatDoNotSwallowTypingAreSafeToBind() {
        #expect(chord("cmd+k").isSafeToBind)
        #expect(chord("f5").isSafeToBind)
        #expect(!chord("k").isSafeToBind)
        #expect(!chord("shift+k").isSafeToBind)
    }

    @Test func sendTextEscapesRoundTrip() {
        let text = "echo a\\b\tc\n\u{1b}[A"
        #expect(SendText.escaped(text) == "echo a\\\\b\\tc\\n\\e[A")
        #expect(SendText.unescaped(SendText.escaped(text)) == text)
        #expect(SendText.unescaped("a\\qb\\") == "a\\qb\\")
    }
}

@Suite struct AppearanceTests {
    @Test func noFileGivesTheDefaults() {
        let appearance = Appearance()
        #expect(appearance.fontFamily == nil)
        #expect(appearance.fontSize == 13)
        #expect(appearance.foreground == nil)
        #expect(appearance.problems.isEmpty)
    }

    @Test func aFileIsReadAndEveryKeyIsOptional() {
        let json = ##"{"font": {"family": "Menlo", "size": 15}, "colors": {"background": "#1E1E1E"}}"##
        let appearance = Appearance(json: Data(json.utf8))
        #expect(appearance.fontFamily == "Menlo")
        #expect(appearance.fontSize == 15)
        #expect(appearance.background == "#1e1e1e")
        #expect(appearance.foreground == nil)
        #expect(appearance.problems.isEmpty)
    }

    @Test func badValuesAreSkippedAndReported() {
        let json = ##"{"font": {"size": 500}, "colors": {"cursor": "red", "foreground": "#ffffff"}}"##
        let appearance = Appearance(json: Data(json.utf8))
        #expect(appearance.fontSize == 13)
        #expect(appearance.cursor == nil)
        #expect(appearance.foreground == "#ffffff")
        #expect(appearance.problems.count == 2)
        #expect(Appearance(json: Data("[]".utf8)).problems.count == 1)

        // A see-through background: kept through the file, solid unless asked.
        #expect(!Appearance().isTranslucent)
        #expect(!String(decoding: Appearance().encoded(), as: UTF8.self).contains("backgroundOpacity"))
        var glass = Appearance(json: Data(#"{"colors":{"backgroundOpacity":0.8,"backgroundBlur":true}}"#.utf8))
        #expect(glass.backgroundOpacity == 0.8)
        #expect(glass.backgroundBlur)
        #expect(glass.isTranslucent)
        #expect(glass.problems.isEmpty)
        glass.backgroundOpacity = 0.654
        #expect(Appearance(json: glass.encoded()).backgroundOpacity == 0.65)
        let faint = Appearance(json: Data(#"{"colors":{"backgroundOpacity":0.1}}"#.utf8))
        #expect(faint.backgroundOpacity == 1)
        #expect(faint.problems == ["colors.backgroundOpacity must be between 0.3 and 1."])
    }

    @Test func whatIsSavedIsWhatIsLoaded() {
        var appearance = Appearance()
        appearance.fontFamily = "JetBrains Mono"
        appearance.fontSize = 14
        appearance.foreground = "#d0d0d0"
        appearance.cursor = "#ff9f0a"
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(Appearance(json: Appearance().encoded()) == Appearance())
    }

    @Test func theBoldSwitchAndThePaletteAreReadAndSaved() {
        var appearance = Appearance()
        #expect(!appearance.boldFont)
        #expect(appearance.palette == nil)

        appearance.boldFont = true
        appearance.palette = Theme.standard.palette.reversed()
        #expect(Appearance(json: appearance.encoded()) == appearance)

        let short = Appearance(json: Data(##"{"colors": {"ansi": ["#000000"]}}"##.utf8))
        #expect(short.palette == nil)
        #expect(short.problems.count == 1)
    }

    @Test func everyThemeIsWholeAndNamedOnce() {
        #expect(Set(Theme.all.map(\.id)).count == Theme.all.count)
        #expect(Set(Theme.all.map(\.name)).count == Theme.all.count)
        for theme in Theme.all {
            let colors = [theme.foreground, theme.background] + theme.palette + (theme.cursor.map { [$0] } ?? [])
            #expect(theme.palette.count == 16, "\(theme.id)")
            // Written as the file would write them, so equal colors compare equal.
            #expect(colors.allSatisfy { RGB(hex: $0)?.hex == $0 }, "\(theme.id)")
        }
    }

    @Test func theFileNamesAThemeAndItsOwnColorsWinOverIt() {
        let plain = Appearance()
        #expect(plain.theme == .standard)
        #expect(plain.textHex == Theme.standard.foreground)
        #expect(plain.ansiHexes == Theme.standard.palette)
        #expect(plain.cursorHex == nil)

        let nord = Appearance(json: Data(##"{"colors": {"theme": "nord", "foreground": "#ffffff"}}"##.utf8))
        #expect(nord.problems.isEmpty)
        #expect(nord.theme.id == "nord")
        #expect(nord.textHex == "#ffffff")
        #expect(nord.backgroundHex == "#2e3440")
        #expect(nord.ansiHexes == Theme.named("nord")?.palette)
        #expect(nord.overridesThemeColors)
        #expect(Appearance(json: nord.encoded()) == nord)

        let unknown = Appearance(json: Data(##"{"colors": {"theme": "beige"}}"##.utf8))
        #expect(unknown.theme == .standard)
        #expect(unknown.problems.count == 1)
    }

    @Test func pickingAThemeDropsTheColorsTheFileHadOfItsOwn() {
        var appearance = Appearance(json: Data(##"{"colors": {"foreground": "#ffffff", "cursor": "#ff9f0a", "backgroundOpacity": 0.8}, "font": {"size": 14}}"##.utf8))
        appearance.use(Theme.named("solarized-dark")!)
        #expect(appearance.textHex == "#839496")
        #expect(appearance.cursorHex == "#93a1a1")
        #expect(!appearance.overridesThemeColors)
        // The rest of the look is not the theme's to change.
        #expect(appearance.backgroundOpacity == 0.8)
        #expect(appearance.fontSize == 14)

        // The standard theme is the absence of a name, so the file stays bare.
        appearance.use(.standard)
        #expect(appearance.themeID == nil)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("theme"))
    }

    @Test func copyingOnSelectIsOffUnlessTheFileSaysOtherwise() {
        var appearance = Appearance()
        #expect(!appearance.copyOnSelect)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("selection"))
        appearance.copyOnSelect = true
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(Appearance(json: Data(#"{"selection": {"copy": true}}"#.utf8)).copyOnSelect)
    }

    @Test func theCursorBlinksUnlessTheFileSaysOtherwise() {
        var appearance = Appearance()
        #expect(appearance.cursorBlinks)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("blink"))

        appearance.cursorBlinks = false
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(!Appearance(json: Data(#"{"cursor": {"blink": false}}"#.utf8)).cursorBlinks)
        #expect(Appearance(json: Data(#"{"cursor": {"blink": "no"}}"#.utf8)).cursorBlinks)
    }

    @Test func theCursorShapeIsReadAndSaved() {
        var appearance = Appearance()
        #expect(appearance.cursorShape == .block)
        for shape in CursorShape.allCases {
            appearance.cursorShape = shape
            #expect(Appearance(json: appearance.encoded()) == appearance)
        }
        #expect(Appearance(json: Data(#"{"cursor": {"shape": "underline"}}"#.utf8)).cursorShape == .underline)

        let unknown = Appearance(json: Data(#"{"cursor": {"shape": "wedge"}}"#.utf8))
        #expect(unknown.cursorShape == .block)
        #expect(unknown.problems.count == 1)
    }

    @Test func theAppFontIsKeptApartFromTheShells() {
        var appearance = Appearance()
        #expect(appearance.appFontFamily == nil)
        #expect(appearance.appFontSize == 13)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("app"))

        appearance.appFontFamily = "Helvetica Neue"
        appearance.appFontSize = 15
        appearance.fontFamily = "Menlo"
        appearance.cursorShape = .bar
        appearance.copyOnSelect = true
        #expect(Appearance(json: appearance.encoded()) == appearance)

        let shellReset = appearance.withDefaultShell
        #expect(shellReset.appFontFamily == "Helvetica Neue")
        #expect(shellReset.appFontSize == 15)
        #expect(shellReset.fontFamily == nil)
        #expect(shellReset.cursorShape == .block)
        #expect(shellReset.copyOnSelect)

        let appReset = appearance.withDefaultApp
        #expect(appReset.appFontFamily == nil)
        #expect(appReset.appFontSize == 13)
        #expect(appReset.fontFamily == "Menlo")
        #expect(appReset.cursorShape == .bar)

        let tooBig = Appearance(json: Data(#"{"app": {"font": {"size": 40}}}"#.utf8))
        #expect(tooBig.diffFontFamily == "Monaco")
        #expect(tooBig.appFontSize == 13)
        #expect(tooBig.problems.count == 1)
    }

    @Test func theDiffFontIsMonacoUnlessSaid() {
        var appearance = Appearance()
        #expect(appearance.diffFontFamily == "Monaco")
        #expect(appearance.diffFontSize == 12)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("diff"))

        appearance.diffFontFamily = "Menlo"
        appearance.diffFontSize = 14
        #expect(Appearance(json: appearance.encoded()) == appearance)
        #expect(appearance.withDefaultShell.diffFontFamily == "Menlo")
        #expect(appearance.withDefaultApp.diffFontFamily == "Monaco")
        #expect(appearance.withDefaultApp.diffFontSize == 12)

        let tooSmall = Appearance(json: Data(#"{"diff": {"font": {"family": "Menlo", "size": 2}}}"#.utf8))
        #expect(tooSmall.diffFontFamily == "Menlo")
        #expect(tooSmall.diffFontSize == 12)
        #expect(tooSmall.problems.count == 1)
    }

    @Test func hexColors() {
        #expect(RGB(hex: "#0a10ff") == RGB(red: 10, green: 16, blue: 255))
        #expect(RGB(red: 10, green: 16, blue: 255).hex == "#0a10ff")
        #expect(RGB(hex: "0a10ff") == nil)
        #expect(RGB(hex: "#0a10f") == nil)
        #expect(RGB(hex: "#+a10ff") == nil)
    }
}


@Suite struct DatabaseIdleSettingTests {
    @Test func theIdleTimeIsReadCheckedAndWrittenOnlyWhenChanged() {
        #expect(Appearance().databaseIdleMinutes == 5)
        #expect(Appearance(json: Data(#"{"database": {"idleMinutes": 0}}"#.utf8)).databaseIdleMinutes == 0)
        let bad = Appearance(json: Data(#"{"database": {"idleMinutes": 9999}}"#.utf8))
        #expect(bad.databaseIdleMinutes == 5 && !bad.problems.isEmpty)
        var changed = Appearance()
        changed.databaseIdleMinutes = 30
        #expect(Appearance(json: changed.encoded()).databaseIdleMinutes == 30)
        #expect(!String(decoding: Appearance().encoded(), as: UTF8.self).contains("idleMinutes"))
    }
}
