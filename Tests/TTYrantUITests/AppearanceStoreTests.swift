import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AppearanceStoreTests {
    /// A store on files of its own, in a folder to remove after.
    private func store(config: String? = nil, themes: [String: String] = [:], isDark: Bool = true) throws -> (AppearanceStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let themesURL = folder.appendingPathComponent("themes")
        try FileManager.default.createDirectory(at: themesURL, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("config.json")
        if let config { try Data(config.utf8).write(to: file) }
        for (id, text) in themes { try Data(text.utf8).write(to: themesURL.appendingPathComponent("\(id).json")) }
        let store = AppearanceStore(fileURL: file, isDark: { isDark })
        store.start()
        return (store, folder)
    }

    private func object(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    @Test func aChangeStaysInItsThemeAndRestoringTakesItBack() throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        let nordFile = store.themesURL.appendingPathComponent("nord.json")
        store.use(Theme.builtIn("nord")!)
        store.editTheme { $0.dark.foreground = "#ffffff" }
        store.edit { $0.setOwn(.backgroundOpacity, 0.8) }
        store.use(Theme.builtIn("dracula")!)
        #expect(store.appearance.theme == Theme.builtIn("dracula"))
        store.use(store.library.theme("nord")!)
        #expect(store.appearance.textHex == "#ffffff")
        store.flush()
        #expect(object(nordFile)?["version"] as? Int == 2)
        // Nord's own, and not in the theme's file.
        #expect(object(nordFile)?["backgroundOpacity"] == nil && store.appearance.backgroundOpacity == 0.8)

        let again = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { true })
        again.start()
        #expect(again.appearance.theme == store.appearance.theme)

        store.removeTheme("nord")
        #expect(store.appearance.theme == Theme.builtIn("nord"))
        #expect(!FileManager.default.fileExists(atPath: nordFile.path))
    }

    @Test(arguments: [true, false])
    func theHalfOnShowFollowsTheSystem(isDark: Bool) throws {
        let (store, folder) = try store(
            config: #"{"version": 2, "colors": {"theme": "nord"}}"#,
            themes: ["nord": ##"{"dark": {"foreground": "#111111"}, "light": {"foreground": "#222222"}}"##], isDark: isDark)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(store.appearance.textHex == (isDark ? "#111111" : "#222222"))
    }

    @Test func aDuplicateIsUsedRenamedAndDeleted() throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.duplicateTheme()
        #expect(store.appearance.theme.id == "soft-copy")
        store.renameTheme("soft-copy", to: "Mine")
        store.editTheme { $0.light.background = "#ffffff" }
        store.flush()
        #expect(object(store.themesURL.appendingPathComponent("soft-copy.json"))?["name"] as? String == "Mine")
        #expect(store.library.theme("soft") == .standard)

        store.removeTheme("soft-copy")
        #expect(store.appearance.themeID == "soft")
        #expect(store.library == ThemeLibrary())
        #expect(store.problems.isEmpty)
    }

    @Test func importedThemesAreAddedBesideTheOthersAndTheFirstIsUsed() async throws {
        let (store, folder) = try store(isDark: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Nord.json")
        try Data(##"{"include": "base.json", "colors": {"editor.background": "#2e3440"}}"##.utf8).write(to: file)
        try Data(##"{"colors": {"editor.foreground": "#d8dee9"}}"##.utf8).write(to: folder.appendingPathComponent("base.json"))
        let theme = try #require(try await ThemeFile.read(file).first?.theme.get())
        store.importThemes([theme, theme])
        store.flush()
        #expect(store.appearance.theme.name == "Nord 2" && store.appearance.textHex == "#d8dee9")
        #expect(store.library.theme("nord-3") != nil && store.library.theme("nord") == Theme.builtIn("nord"))
        #expect(object(store.themesURL.appendingPathComponent("nord-2.json"))?["light"] == nil)
    }

    @Test func anExtensionIsReadFromItsArchive() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let themes = folder.appendingPathComponent("extension/themes")
        try FileManager.default.createDirectory(at: themes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = #"{"contributes": {"themes": [{"label": "Sea", "path": "./themes/sea [1]*.json"}, {"label": "Gone", "path": "./themes/sea*.json"}]}}"#
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("extension/package.json"))
        try Data(##"{"colors": {"editor.background": "#101010", "editor.foreground": "#fff"}}"##.utf8)
            .write(to: themes.appendingPathComponent("sea [1]*.json"))
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.arguments = ["-qr", "sea.vsix", "extension"]
        try zip.run()
        zip.waitUntilExit()

        let found = try await ThemeFile.read(folder.appendingPathComponent("sea.vsix"))
        #expect(found.map(\.name) == ["Sea", "Gone"])
        #expect(try found[0].theme.get().dark.foreground == "#ffffff")
        // Its path is not taken as a pattern.
        #expect(throws: ThemeImportProblem.self) { try found[1].theme.get() }

        let broken = folder.appendingPathComponent("broken.vsix")
        try Data("no".utf8).write(to: broken)
        await #expect(throws: ThemeImportProblem.self) { try await ThemeFile.read(broken) }
    }

    @Test func anOldConfigFilesColorsMoveToTheThemesFile() throws {
        let (store, folder) = try store(
            config: ##"{"colors": {"theme": "nord", "foreground": "#ffffff"}, "cursor": {"shape": "bar"}}"##)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.flush()
        #expect(store.appearance.textHex == "#ffffff")
        #expect(store.appearance.cursorShape == .bar)
        #expect(object(store.themesURL.appendingPathComponent("nord.json"))?["dark"] as? [String: String] == ["foreground": "#ffffff"])
        let config = object(folder.appendingPathComponent("config.json"))
        #expect(config?["version"] as? Int == 3)
        #expect(config?["carriedOver"] == nil && config?["takeFromTheme"] == nil)
        #expect((config?["cursor"] as? [String: String]) == ["shape": "bar"])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.json.v1.bak").path))
    }

    /// Version 2 of the config file: each theme held its font, cursor and opacity.
    @Test func whatEachThemeSetMovesToTheConfigFileAsItsOwn() throws {
        let nord = ##"{"dark": {"foreground": "#111111"}, "backgroundOpacity": 0.8, "font": {"family": "Menlo", "size": 15}, "cursor": {"blink": false}}"##
        let (store, folder) = try store(
            config: #"{"version": 2, "colors": {"theme": "nord"}, "font": {"size": 12}}"#,
            themes: ["nord": nord, "dracula": #"{"backgroundOpacity": 0.5}"#])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(store.appearance.terminalFont == TerminalFont(family: "Menlo", size: 15))
        #expect(store.appearance.backgroundOpacity == 0.8 && !store.appearance.cursorBlinks)
        #expect(store.appearance.textHex == "#111111")
        store.flush()
        let configURL = folder.appendingPathComponent("config.json")
        let config = object(configURL)
        #expect(config?["version"] as? Int == 3 && config?["takeFromTheme"] == nil)
        #expect((config?["themes"] as? [String: Any]).map { Set($0.keys) } == ["nord", "dracula"])
        #expect((config?["font"] as? [String: Double]) == ["size": 12])
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.json.v2.bak").path))

        // Each theme looks as it did, and a change to a theme leaves them out of its file.
        store.use(store.library.theme("dracula")!)
        #expect(store.appearance.backgroundOpacity == 0.5 && store.appearance.terminalFont == TerminalFont(size: 12))
        store.use(Theme.builtIn("gruvbox")!)
        #expect(store.appearance.terminalLook == store.appearance.terminalDefaults)
        store.use(store.library.theme("nord")!)
        store.editTheme { $0.dark.foreground = "#222222" }
        store.flush()
        let saved = object(store.themesURL.appendingPathComponent("nord.json"))
        #expect(saved.map { Set($0.keys) } == ["dark", "version"])
        let again = AppearanceStore(fileURL: configURL, isDark: { true })
        again.start()
        #expect(again.appearance.terminalFont == TerminalFont(family: "Menlo", size: 15) && again.appearance.backgroundOpacity == 0.8)
    }

    /// Changing a theme never made a config file, so there is no version to upgrade from.
    @Test func withoutAConfigFileWhatAThemeSetIsStillTaken() throws {
        let (store, folder) = try store(themes: ["soft": ##"{"dark": {"foreground": "#111111"}, "backgroundOpacity": 0.7, "font": {"size": 15}}"##])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(store.appearance.terminalFont.size == 15 && store.appearance.backgroundOpacity == 0.7)
        store.editTheme { $0.dark.foreground = "#222222" }
        store.flush()
        let configURL = folder.appendingPathComponent("config.json")
        #expect(object(configURL)?["version"] as? Int == 3)
        #expect(object(store.themesURL.appendingPathComponent("soft.json")).map { Set($0.keys) } == ["dark", "version"])
        let again = AppearanceStore(fileURL: configURL, isDark: { true })
        again.start()
        #expect(again.appearance.terminalFont.size == 15 && again.appearance.backgroundOpacity == 0.7)
        #expect(again.appearance.textHex == "#222222")

        // With nothing to take, no config file is made.
        let (bare, other) = try self.store(themes: ["nord": ##"{"dark": {"foreground": "#111111"}}"##])
        defer { try? FileManager.default.removeItem(at: other) }
        bare.flush()
        #expect(!FileManager.default.fileExists(atPath: other.appendingPathComponent("config.json").path))
    }

    /// A theme's file with a slip in it at the first launch, fixed while the app runs.
    @Test func aThemesFileThatDidNotReadIsTakenFromOnceItIsFixed() async throws {
        let (store, folder) = try store(
            config: #"{"version": 2, "colors": {"theme": "nord"}}"#,
            themes: ["nord": ##"{"dark": {"foreground": "#111111"}, "cursor": {"shape": "bar"}"##])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(store.appearance.themesToTakeFrom == ["nord"] && store.appearance.cursorShape == .block)
        store.flush()
        #expect(object(folder.appendingPathComponent("config.json"))?["themesToTakeFrom"] as? [String] == ["nord"])

        let file = store.themesURL.appendingPathComponent("nord.json")
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(##"{"dark": {"foreground": "#111111"}, "cursor": {"shape": "bar"}}"##.utf8))
        try handle.close()
        for _ in 0..<200 where store.appearance.cursorShape != .bar { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.appearance.cursorShape == .bar && store.appearance.themesToTakeFrom.isEmpty)
        #expect(store.appearance.textHex == "#111111")
        store.flush()
        #expect(object(folder.appendingPathComponent("config.json"))?["themesToTakeFrom"] == nil)
    }

    /// Its file was deleted outside the app, and what it had of its own stayed in the config file.
    @Test func aNewThemeDoesNotStartWithWhatADeletedOneOfItsNameHad() throws {
        let (store, folder) = try store(config: #"{"version": 3, "themes": {"new-theme": {"font": {"size": 20}}}}"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.newTheme()
        #expect(store.appearance.theme.id == "new-theme")
        #expect(store.appearance.terminalFont.size == 13 && store.appearance.themeLooks.isEmpty)
    }

    @Test func aCopyOfAThemeStartsWithItsOwnAndADeletedThemesAreForgotten() throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.use(Theme.builtIn("nord")!)
        store.edit { $0.setOwn(.fontSize, 17) }
        store.duplicateTheme()
        let copy = store.appearance.theme.id
        #expect(copy == "nord-copy" && store.appearance.terminalFont.size == 17)
        store.edit { $0.setOwn(.fontSize, 9) }
        store.use(Theme.builtIn("nord")!)
        #expect(store.appearance.terminalFont.size == 17)

        store.removeTheme(copy)
        #expect(store.appearance.themeLooks[copy] == nil)
        // Restoring a built-in theme takes back its colors only.
        store.removeTheme("nord")
        #expect(store.appearance.themeLooks["nord"]?.fontSize == 17)
    }

    @Test func anEditToAThemesFileShowsAndAMistakeInItIsKept() async throws {
        let (store, folder) = try store(
            config: #"{"version": 2, "colors": {"theme": "nord"}}"#, themes: ["nord": ##"{"dark": {"foreground": "#111111"}}"##])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(store.appearance.textHex == "#111111")
        let file = store.themesURL.appendingPathComponent("nord.json")

        func write(_ text: String, until done: () -> Bool) async throws {
            // In place, as some editors save.
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
            for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(done())
        }
        try await write(##"{"dark": {"foreground": "#222222"}}"##) { store.appearance.textHex == "#222222" }
        let broken = #"{"dark": {"foreground": "teal"}}"#
        try await write(broken) { !store.problems.isEmpty }
        #expect(store.appearance.textHex == "#222222")
        store.editTheme { $0.dark.foreground = "#333333" }
        store.flush()
        #expect(try String(contentsOf: file, encoding: .utf8) == broken)
    }

    @Test func aThemesFileFromANewerBuildIsUsedAndNotSavedOver() throws {
        let (store, folder) = try store(
            config: #"{"version": 2, "colors": {"theme": "nord"}}"#,
            themes: ["nord": ##"{"version": 99, "dark": {"foreground": "#111111"}}"##])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(store.appearance.textHex == "#111111")
        #expect(!store.canChangeTheme)
        #expect(store.problems.count == 1)
    }

    /// The app's border, the panels and the terminals each have a color of their own.
    /// The restart: another store on the same file reads what this one saved.
    @Test func eachLanguagesIndentIsThereAfterARestart() throws {
        let (store, folder) = try store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.edit {
            $0.setEditorIndent(CodeIndent(usesSpaces: true, width: 2), of: "sql")
            $0.setEditorIndent(CodeIndent(usesSpaces: false, width: 8), of: "bash")
        }
        store.flush()
        let again = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { true })
        again.start()
        #expect(again.appearance.editorIndent(of: "sql") == CodeIndent(usesSpaces: true, width: 2))
        #expect(again.appearance.editorIndent(of: "bash") == CodeIndent(usesSpaces: false, width: 8))
        #expect(again.appearance.problems.isEmpty)

        again.edit { $0 = $0.withDefaultCodeEditor }
        again.flush()
        let third = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { true })
        third.start()
        #expect(third.appearance.editorIndents.isEmpty)
    }

    @Test func theWindowsColorsChangeApart() {
        let chrome = ChromeColors()
        var appearance = Appearance()
        chrome.follow(appearance)
        let (bar, border, panel) = (chrome.color(.tabBar), chrome.border, appearance.panelColor)

        func change(_ path: WritableKeyPath<Theme.Colors, String>, to hex: String) {
            var theme = Theme.standard
            theme.dark[keyPath: path] = hex
            appearance.use(theme)
            chrome.follow(appearance)
        }
        change(\.background, to: "#212734")
        #expect(appearance.backgroundColor == NSColor(hex: "#212734"))
        #expect(appearance.panelColor == panel && chrome.color(.tabBar) == bar && chrome.border == border)

        change(\.appBorder, to: "#f0f0f0")
        #expect(chrome.border == NSColor(hex: "#f0f0f0"))
        #expect(chrome.color(.text, on: .border).rgb?.isLight == false && !chrome.isLight)
        #expect(appearance.panelColor == panel && chrome.color(.tabBar) == bar)

        change(\.panelBackground, to: "#402020")
        #expect(appearance.panelColor == NSColor(hex: "#402020"))
        #expect(chrome.color(.tabBar) != bar && chrome.border == border)
    }
}
