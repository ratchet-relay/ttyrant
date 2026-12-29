import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

extension SharedThemeTests {
/// The Settings window has the theme's colors, and is light or dark as it is, whatever macOS is set to.
@MainActor
@Suite(.serialized) struct SettingsThemeTests {
    private final class System { var isDark = true }

    private func isLight(_ window: NSWindow) -> Bool {
        window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
    }

    /// Says that macOS turned light or dark, without turning the other tests' windows.
    private func tellOfSystemChange() {
        NSApp.willChangeValue(for: \.effectiveAppearance)
        NSApp.didChangeValue(for: \.effectiveAppearance)
    }

    @Test func settingsFollowTheThemeAndTheSystem() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { ChromeColors.shared.follow(Appearance()) }
        let system = System()
        let store = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { system.isDark })
        store.start()
        // Light even while macOS is dark.
        var light = Theme.standard
        light.dark = light.light
        store.importThemes([light])
        let settings = SettingsWindowController(
            keybindings: KeybindingStore(), appearance: store, agents: AgentStore(), plugins: PluginStore(sources: { [] }),
            openFile: { _ in }, newShortcut: {}, scrollbackOver: { _ in 0 })
        let window = try #require(settings.window)
        defer { window.close() }
        #expect(isLight(window))

        // A dialog that is open turns with the window.
        window.orderBack(nil)
        let dialog = try #require(DialogSheet.show(Text("Shortcut"), titled: "New Custom Shortcut", on: window))
        defer { dialog.close() }
        let sheet = try #require(window.attachedSheet)
        #expect(isLight(sheet))
        store.use(.standard)
        #expect(await waitUntil { !isLight(window) })
        #expect(!isLight(sheet))

        // The theme has a light half, for when macOS turns light.
        system.isDark = false
        tellOfSystemChange()
        #expect(await waitUntil { isLight(window) })
        #expect(isLight(sheet))
    }

    @Test func settingsHaveTheThemesColors() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defer { ChromeColors.shared.follow(Appearance()) }
        let store = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { true })
        store.start()
        var purple = Theme.standard
        purple.dark.panelBackground = "#1e1e2e"
        purple.dark.parts[.accent] = "#cba6f7"
        store.importThemes([purple])
        let settings = SettingsWindowController(
            keybindings: KeybindingStore(), appearance: store, agents: AgentStore(), plugins: PluginStore(sources: { [] }),
            openFile: { _ in }, newShortcut: {}, scrollbackOver: { _ in 0 })
        let window = try #require(settings.window)
        defer { window.close() }

        // Nothing here waits until the window is drawn: other tests' windows set the shared colors too.
        #expect(window.backgroundColor.hex == "#1e1e2e")
        // No terminal window is open to tell the parts of the app.
        #expect(ChromeColors.shared.color(.accent).rgb?.hex == "#cba6f7")

        // The chosen page is filled with the theme's accent, with text that reads on it.
        window.orderBack(nil)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        // Drawing into a picture shifts the color a little, but not its hue: purple, where the system's accent is blue.
        var accent = 0
        for x in stride(from: 0, to: image.pixelsWide, by: 2) {
            for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(color.hueComponent - 0.74) < 0.03, color.saturationComponent > 0.15, color.alphaComponent > 0.9 { accent += 1 }
            }
        }
        #expect(accent > 500, "\(accent)")

        // An open window follows a change.
        purple.dark.panelBackground = "#2e1e1e"
        store.importThemes([purple])
        #expect(await waitUntil { window.backgroundColor.hex == "#2e1e1e" })
    }

    /// How many of a view's pixels, of every fourth, `matches` is true for.
    private func count(in root: some View, _ matches: (NSColor) -> Bool) throws -> Int {
        let view = NSHostingView(rootView: root.environment(\.controlActiveState, .key))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 120)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        var count = 0
        for x in stride(from: 0, to: image.pixelsWide, by: 2) {
            for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.3, matches(color) { count += 1 }
            }
        }
        return count
    }

    private func use(accent: String, panel: String = "#1e1e2e") {
        var theme = Theme.standard
        theme.dark.panelBackground = panel
        theme.dark.parts[.accent] = accent
        theme.dark.parts[.text] = accent
        theme.dark.parts[.secondaryText] = accent
        var appearance = Appearance()
        appearance.use(theme)
        appearance.systemIsDark = true
        ChromeColors.shared.follow(appearance)
    }

    /// Only what is filled with the accent has it: text, links, faint fills
    /// and the labels of buttons are the system's, also in a theme whose own
    /// text could not be read here.
    @Test func theThemesColorsStayOffTextLinksAndButtons() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        use(accent: "#ff0000")
        func isRed(_ color: NSColor) -> Bool { color.redComponent > color.blueComponent + 0.3 && color.redComponent > color.greenComponent + 0.3 }
        let plain = VStack {
            Text("Name")
            Text("Note").foregroundStyle(.secondary)
            Link("More", destination: URL(string: "https://example.com")!)
            Button("Delete") {}.disabled(true)
            Button("New Custom Shortcut…") {}
            Text("Chip").padding(4).background(.quaternary)
        }
        #expect(try count(in: plain.accentFills(), isRed) == 0)
        let row = SidebarList(items: [SettingsSection.general], selection: .constant(.general))
        #expect(try count(in: row.accentFills(), isRed) > 200)
        // The connection dialog has the same list, and a sheet over Settings takes over what is set there.
        #expect(try count(in: row, isRed) == 0)
        #expect(try count(in: row.systemFills().accentFills(), isRed) == 0)
    }

    /// An imported theme can have an accent that is nearly its panels' color.
    @Test func anAccentTooCloseToThePanelsIsMoved() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        let panel = try #require(RGB(hex: "#011627"))
        use(accent: "#122d42", panel: "#011627")
        let moved = try #require(ChromeColors.shared.accentToSee?.hex.flatMap(RGB.init(hex:)))
        #expect(moved.contrast(with: panel) >= 3)
        // The main button is filled with it too.
        func isMoved(_ color: NSColor) -> Bool {
            abs(color.redComponent - Double(moved.red) / 255) < 0.08 && abs(color.greenComponent - Double(moved.green) / 255) < 0.08
                && abs(color.blueComponent - Double(moved.blue) / 255) < 0.08
        }
        #expect(try count(in: Button("Sign In") {}.accentButton(), isMoved) > 200)
        use(accent: "#cba6f7", panel: "#011627")
        #expect(ChromeColors.shared.accentToSee?.hex == "#cba6f7")
    }
}
}
