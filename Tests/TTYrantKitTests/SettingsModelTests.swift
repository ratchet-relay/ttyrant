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

    @Test func anAddedChordKeepsTheOthers() {
        var bindings = Keybindings()
        bindings.addChord(chord("ctrl+l"), for: .clear)
        #expect(bindings.chords(for: .clear) == [chord("cmd+k"), chord("ctrl+l")])
        #expect(bindings.userEntries == [chord("ctrl+l"): .bind(.action(.clear))])
        #expect(!bindings.isDefault(.clear))
        #expect(reloaded(bindings) == bindings)
    }

    @Test func anAddedChordIsTakenFromTheActionThatHadIt() {
        var bindings = Keybindings()
        bindings.addChord(chord("cmd+t"), for: .newWindow)
        #expect(bindings.chords(for: .newWindow) == [chord("cmd+n"), chord("cmd+t")])
        #expect(bindings.chords(for: .newTab).isEmpty)
    }

    @Test func replacingOneChordLeavesTheOthers() {
        var bindings = Keybindings()
        bindings.addChord(chord("ctrl+l"), for: .clear)
        bindings.replaceChord(chord("cmd+k"), with: chord("ctrl+shift+k"), for: .clear)
        #expect(bindings.chords(for: .clear) == [chord("ctrl+l"), chord("ctrl+shift+k")])
        #expect(bindings.bindings[chord("cmd+k")] == nil)

        bindings.replaceChord(chord("ctrl+shift+k"), with: chord("cmd+k"), for: .clear)
        bindings.removeBinding(chord("ctrl+l"))
        #expect(bindings.userEntries.isEmpty)
    }

    @Test func aTextShortcutMovesToAnotherChord() {
        var bindings = Keybindings()
        bindings.setSendText("ls\n", for: chord("cmd+shift+l"))
        bindings.moveBinding(from: chord("cmd+shift+l"), to: chord("cmd+k"))
        #expect(bindings.bindings[chord("cmd+k")] == .sendText("ls\n"))
        #expect(bindings.bindings[chord("cmd+shift+l")] == nil)
        #expect(bindings.chords(for: .clear).isEmpty)
    }

    @Test func targetsAreNamedForConflicts() {
        #expect(BindingTarget.action(.splitRight).title == "Split Right")
        #expect(BindingTarget.sendText("ls\n").title == "typing “ls\\n”")
        #expect(BindingTarget.runCommand(ShellCommand("open .")).title == "running “open .”")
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
        appearance.selection = "#334455"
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
            let colors = [theme.foreground, theme.background] + theme.palette + [theme.cursor, theme.selection].compactMap(\.self)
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

    @Test func theSelectionTakesTheThemesColorAndTheFilesOwnWinsOverIt() {
        for theme in Theme.all {
            var appearance = Appearance()
            appearance.themeID = theme.id
            #expect(appearance.selectionHex == theme.selection ?? appearance.selectionHex, "\(theme.id)")
            // SwiftTerm's own.
            #expect(appearance.selectionHex != "#00a6b2", "\(theme.id)")
            #expect(appearance.selectionHex != appearance.backgroundHex, "\(theme.id)")
        }

        // Soft has none: it is made from the background in use.
        var soft = Appearance()
        #expect(soft.selectionHex == "#515356")
        soft.background = "#000000"
        #expect(soft.selectionHex == "#404040")
        soft.background = "#ffffff"
        #expect(soft.selectionHex == "#d1d1d1")

        var nord = Appearance(json: Data(##"{"colors": {"theme": "nord", "selection": "#FFCC00"}}"##.utf8))
        #expect(nord.problems.isEmpty)
        #expect(nord.selectionHex == "#ffcc00")
        #expect(nord.overridesThemeColors)
        nord.use(nord.theme)
        #expect(nord.selectionHex == "#4c566a")
        #expect(!nord.overridesThemeColors)
        #expect(!String(decoding: nord.encoded(), as: UTF8.self).contains("selection"))

        let bad = Appearance(json: Data(##"{"colors": {"selection": "teal"}}"##.utf8))
        #expect(bad.selection == nil)
        #expect(bad.problems.count == 1)
    }

    @Test func selectedTextIsBlackOrWhiteWhicheverReadsBetter() {
        func text(on selection: String) -> String {
            var appearance = Appearance()
            appearance.selection = selection
            return appearance.selectionTextHex
        }
        #expect(text(on: "#000000") == "#ffffff")
        #expect(text(on: "#ffffff") == "#000000")
        #expect(text(on: "#283457") == "#ffffff")
        #expect(text(on: "#b3d7ff") == "#000000")
        // Either side of where the two contrasts meet, both darker than half.
        #expect(text(on: "#757575") == "#ffffff")
        #expect(text(on: "#767676") == "#000000")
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

    @Test func theScrollbackIsReadCheckedAndWrittenOnlyWhenChanged() {
        var appearance = Appearance()
        #expect(appearance.scrollbackLines == 5_000)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("scrollback"))
        appearance.scrollbackLines = 20_000
        #expect(Appearance(json: appearance.encoded()) == appearance)
        let bad = Appearance(json: Data(#"{"scrollback": {"lines": 5}}"#.utf8))
        #expect(bad.scrollbackLines == 5_000 && !bad.problems.isEmpty)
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

    @Test func theAppFontIsSavedOnlyWhenSet() {
        var appearance = Appearance()
        #expect(appearance.appFontFamily == nil)
        #expect(appearance.appFontSize == 13)
        #expect(!String(decoding: appearance.encoded(), as: UTF8.self).contains("app"))

        appearance.appFontFamily = "Helvetica Neue"
        appearance.appFontSize = 15
        #expect(Appearance(json: appearance.encoded()) == appearance)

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
        #expect(appearance.withDefaultAppearance.diffFontFamily == "Menlo")
        #expect(appearance.withDefaultGit.diffFontFamily == "Monaco")
        #expect(appearance.withDefaultGit.diffFontSize == 12)

        let tooSmall = Appearance(json: Data(#"{"diff": {"font": {"family": "Menlo", "size": 2}}}"#.utf8))
        #expect(tooSmall.diffFontFamily == "Menlo")
        #expect(tooSmall.diffFontSize == 12)
        #expect(tooSmall.problems.count == 1)
    }

    /// Each settings page resets what it shows, and only that.
    @Test func eachPageRestoresOnlyItsOwnDefaults() {
        var changed = Appearance()
        changed.themeID = "nord"
        changed.matchesSystem = true
        changed.appFontFamily = "Helvetica Neue"
        changed.fontFamily = "Menlo"
        changed.foreground = "#ffffff"
        changed.selection = "#334455"
        changed.backgroundOpacity = 0.8
        changed.cursorShape = .bar
        changed.copyOnSelect = true
        changed.scrollbackLines = 20_000
        changed.agentClearPercent = 60
        changed.gitShowsUntracked = false
        changed.connectionsShowSystemSchemas = true
        changed.databaseIdleMinutes = 30
        changed.databaseHintsParameters = false

        let appearance = changed.withDefaultAppearance
        #expect(appearance.themeID == nil)
        #expect(!appearance.matchesSystem)
        #expect(appearance.appFontFamily == nil)
        #expect(appearance.fontFamily == "Menlo")
        #expect(appearance.foreground == "#ffffff")

        let terminal = changed.withDefaultTerminal
        #expect(terminal.fontFamily == nil)
        #expect(terminal.foreground == nil)
        #expect(terminal.selection == nil)
        #expect(terminal.backgroundOpacity == 1)
        #expect(terminal.cursorShape == .block)
        #expect(!terminal.copyOnSelect)
        #expect(terminal.scrollbackLines == Appearance.defaultScrollbackLines)
        #expect(terminal.themeID == "nord")
        #expect(terminal.appFontFamily == "Helvetica Neue")
        #expect(terminal.agentClearPercent == 60)

        let git = changed.withDefaultGit
        #expect(git.gitShowsUntracked)
        #expect(git.agentClearPercent == 60)

        let agents = changed.withDefaultAgents
        #expect(agents.agentClearPercent == Appearance.defaultAgentClearPercent)
        #expect(!agents.gitShowsUntracked)
        #expect(agents.databaseIdleMinutes == 30)

        let databases = changed.withDefaultDatabases
        #expect(databases.databaseIdleMinutes == Appearance.defaultDatabaseIdleMinutes)
        #expect(!databases.connectionsShowSystemSchemas)
        #expect(databases.copyOnSelect)
        #expect(databases.agentClearPercent == 60)

        // Every change above is undone by one page or another.
        let all = changed.withDefaultAppearance.withDefaultTerminal.withDefaultGit
            .withDefaultAgents.withDefaultDatabases
        #expect(all == Appearance())
    }

    @Test func panelSettingsAreReadSavedAndReset() {
        let plain = Appearance()
        for key in ["diff", "git", "agents", "connections"] {
            #expect(!String(decoding: plain.encoded(), as: UTF8.self).contains("\"\(key)\""))
        }

        var changed = Appearance()
        changed.diffWraps = false
        changed.diffContextLines = 8
        changed.diffIgnoresWhitespace = true
        changed.diffColorsSyntax = false
        changed.gitShowsUntracked = false
        changed.gitConfirmsDiscard = false
        changed.gitMessageGuide = true
        changed.agentActivityLines = 5
        changed.agentShowsReviewCount = false
        changed.agentSubmitsReview = true
        changed.agentTellsPullRequestNews = true
        changed.agentClearByTokens = true
        changed.agentClearTokens = 250_000
        changed.agentUsageBar = false
        changed.agentUsageBorder = true
        changed.agentUsageBorderWidth = 1.25
        changed.agentUsageColors.middle = RGB(red: 1, green: 2, blue: 3)
        changed.connectionsShowSystemSchemas = true
        changed.connectionsOpenCurrentDatabase = true
        #expect(Appearance(json: changed.encoded()) == changed)
        #expect(changed.withDefaultGit.withDefaultAgents.withDefaultDatabases == plain)

        let file = #"{"diff": {"context": 2.5}, "agents": {"activityLines": 9, "clearAt": 60, "reviewCount": false, "submitsReview": true}, "git": {"untracked": false}}"#
        let read = Appearance(json: Data(file.utf8))
        #expect(read.diffContextLines == 3)
        #expect(read.agentActivityLines == 3)
        #expect(read.agentClearPercent == 60)
        #expect(!read.agentShowsReviewCount)
        #expect(read.agentSubmitsReview)
        #expect(!read.gitShowsUntracked)
        #expect(read.problems.count == 2)
    }

    @Test func returningToTheLastTabIsOffUntilChosen() {
        let plain = Appearance()
        #expect(!plain.closingReturnsToLastTab)
        #expect(!String(decoding: plain.encoded(), as: UTF8.self).contains("\"tabs\""))
        var changed = plain
        changed.closingReturnsToLastTab = true
        #expect(Appearance(json: changed.encoded()) == changed)
    }

    @Test func theGitHubCLIIsTheFallbackUntilTurnedOff() {
        let plain = Appearance()
        #expect(plain.gitHubFallsBackToCLI)
        #expect(!String(decoding: plain.encoded(), as: UTF8.self).contains("\"accounts\""))
        var changed = plain
        changed.gitHubFallsBackToCLI = false
        #expect(Appearance(json: changed.encoded()) == changed)
    }

    /// Settings once had a switch for the line under each workspace.
    @Test func theOldWorkspacesSettingIsIgnoredAndDropped() {
        let read = Appearance(json: Data(#"{"workspaces": {"summary": false}}"#.utf8))
        #expect(read == Appearance())
        #expect(read.problems.isEmpty)
        #expect(!String(decoding: read.encoded(), as: UTF8.self).contains("workspaces"))
    }

    @Test func theGaugeIsOnTheScaleOfTheWholeWindow() {
        var agent = Agent(paneID: "p", since: Date())
        #expect(ClearMark(percent: 60).gauge(agent) == nil)
        agent.contextPercent = 16
        #expect(ClearMark(percent: 60).gauge(agent) == .init(fill: 0.16, mark: 0.6))
        #expect(ClearMark(percent: 0).gauge(agent) == nil)
        // In tokens, by the window when it is known, and else by the share.
        let mark = ClearMark(percent: 60, tokens: 100_000)
        #expect(mark.gauge(agent) == nil)
        agent.contextTokens = 50_000
        agent.contextPercent = 25
        #expect(mark.gauge(agent) == .init(fill: 0.25, mark: 0.5))
        agent.contextWindow = 1_000_000
        #expect(mark.gauge(agent) == .init(fill: 0.05, mark: 0.1))
        // Just cleared.
        (agent.contextTokens, agent.contextPercent, agent.contextWindow) = (0, 0, nil)
        #expect(mark.gauge(agent) == .init(fill: 0, mark: 0.5))
        // A mark past the end of the window has no place on the bar.
        #expect(ClearMark(percent: 60, tokens: 360_000).gauge(agent) == .init(fill: 0, mark: nil))
    }

    @Test func theGaugeIsEmptyWhileTheContextIsNotKnown() {
        var agent = Agent(paneID: "p", since: Date())
        #expect(ClearMark(percent: 60).emptyGauge(agent) == .init(fill: 0, mark: 0.6))
        #expect(ClearMark(percent: 0).emptyGauge(agent) == nil)
        let mark = ClearMark(percent: 60, tokens: 100_000)
        #expect(mark.emptyGauge(agent) == .init(fill: 0, mark: 0.5))
        agent.contextWindow = 1_000_000
        #expect(mark.emptyGauge(agent) == .init(fill: 0, mark: 0.1))
        #expect(ClearMark(percent: 60, tokens: 2_000_000).emptyGauge(agent) == .init(fill: 0, mark: nil))
    }

    @Test func clearMarkGoesByTokensWhenAsked() {
        let file = #"{"agents": {"clearBy": "tokens", "clearAtTokens": 150000}}"#
        let read = Appearance(json: Data(file.utf8))
        #expect(read.agentClearMark == ClearMark(percent: 80, tokens: 150_000))
        #expect(read.problems.isEmpty)
        // A file without the keys keeps going by the share of the window.
        #expect(Appearance().agentClearMark == ClearMark(percent: 80))
        let bad = Appearance(json: Data(#"{"agents": {"clearBy": "vibes", "clearAtTokens": 5}}"#.utf8))
        #expect(bad.agentClearMark == ClearMark(percent: 80))
        #expect(bad.problems.count == 2)

        var agent = Agent(paneID: "p", since: Date())
        agent.contextPercent = 18
        agent.contextTokens = 180_000
        #expect(ClearMark(percent: 80, tokens: 180_000).isDue(agent))
        #expect(!ClearMark(percent: 80, tokens: 200_000).isDue(agent))
        #expect(!ClearMark(percent: 80).isDue(agent))
        #expect(ClearMark(percent: 15).isDue(agent))
        // Zero turns the mark off, whatever it goes by.
        #expect(!ClearMark(percent: 0, tokens: 100_000).isDue(agent))
        #expect(ClearMark(percent: 80, tokens: 180_000).threshold == "180k tokens")
        #expect(ClearMark(percent: 80).threshold == "80% full")
        #expect(ClearMark(percent: 80, tokens: 360_000).progress(agent) == 0.5)
        #expect(ClearMark(percent: 80, tokens: 90_000).progress(agent) == 1)
        #expect(ClearMark(percent: 36).progress(agent) == 0.5)
        // Off, there is nothing to fill toward.
        #expect(ClearMark(percent: 0).progress(agent) == nil)

        let colors = UsageColors(
            start: RGB(red: 0, green: 200, blue: 0), middle: RGB(red: 200, green: 200, blue: 0),
            full: RGB(red: 200, green: 0, blue: 0))
        #expect(colors.at(0) == colors.start)
        #expect(colors.at(0.25) == RGB(red: 100, green: 200, blue: 0))
        #expect(colors.at(0.5) == colors.middle)
        #expect(colors.at(2) == colors.full)
        let picked = Appearance(json: Data(##"{"agents": {"usageColors": ["#000000", "#ffffff", "#ff0000"]}}"##.utf8))
        #expect(picked.agentUsageColors.full == RGB(red: 255, green: 0, blue: 0))
        #expect(Appearance(json: Data(##"{"agents": {"usageColors": ["#000000"]}}"##.utf8)).problems.count == 1)
        #expect(Appearance(json: Data(#"{"agents": {"usageBorderWidth": 1.3}}"#.utf8)).agentUsageBorderWidth == 1.25)
        let thick = Appearance(json: Data(#"{"agents": {"usageBorderWidth": 9}}"#.utf8))
        #expect(thick.agentUsageBorderWidth == 0.75)
        #expect(thick.problems.count == 1)
    }

    @Test func commitMessageGuide() {
        #expect(CommitMessageGuide.problem(in: "Fix the thing") == nil)
        #expect(CommitMessageGuide.problem(in: String(repeating: "x", count: 51))?.contains("51") == true)
        #expect(CommitMessageGuide.problem(in: "Summary\nbody right away")?.contains("line 2") == true)
        #expect(CommitMessageGuide.problem(in: "Summary\n\n" + String(repeating: "y", count: 73))?.contains("Line 3") == true)
        #expect(CommitMessageGuide.problem(in: "Summary\n\n" + String(repeating: "y", count: 72)) == nil)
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

@Suite struct QueryEditorSettingTests {
    @Test func whatTheEditorOffersIsReadWrittenOnlyWhenChangedAndReset() {
        let plain = Appearance()
        #expect(plain.databaseCompletes && plain.databaseCompletesObjects && plain.databaseHintsParameters)
        let text = String(decoding: plain.encoded(), as: UTF8.self)
        #expect(!text.contains("autocomplete") && !text.contains("parameterHints"))
        for setting in [\Appearance.databaseCompletes, \.databaseCompletesObjects, \.databaseHintsParameters] {
            var changed = Appearance()
            changed[keyPath: setting] = false
            let again = Appearance(json: changed.encoded())
            #expect(again == changed && again.problems.isEmpty)
            #expect(changed.withDefaultDatabases == plain)
        }
    }
}

@Suite struct DatabaseRowSettingTests {
    @Test func theRowLimitsAreReadCheckedAndWrittenOnlyWhenChanged() {
        #expect(Appearance().databaseRowLimit == 1_000 && Appearance().databaseMaxRows == 100_000)
        let read = Appearance(json: Data(#"{"database": {"rowLimit": 250, "maxRows": 5000}}"#.utf8))
        #expect(read.databaseRowLimit == 250 && read.databaseMaxRows == 5_000 && read.problems.isEmpty)
        let bad = Appearance(json: Data(#"{"database": {"rowLimit": 0, "maxRows": 99999999}}"#.utf8))
        #expect(bad.databaseRowLimit == 1_000 && bad.databaseMaxRows == 100_000 && bad.problems.count == 2)
        var changed = Appearance()
        changed.databaseRowLimit = 5_000
        changed.databaseMaxRows = 500_000
        let again = Appearance(json: changed.encoded())
        #expect(again.databaseRowLimit == 5_000 && again.databaseMaxRows == 500_000 && again.databaseIdleMinutes == 5)
        #expect(changed.withDefaultDatabases == Appearance())
        let plain = String(decoding: Appearance().encoded(), as: UTF8.self)
        #expect(!plain.contains("rowLimit") && !plain.contains("maxRows"))
    }
}
