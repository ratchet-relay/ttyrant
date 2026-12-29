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
        let settings = SettingsWindowController(
            keybindings: KeybindingStore(), appearance: store, agents: AgentStore(), plugins: PluginStore(sources: { [] }),
            openFile: { _ in }, newShortcut: {}, scrollbackOver: { _ in 0 })
        let window = try #require(settings.window)
        defer { window.close() }

        var purple = Theme.standard
        purple.dark.panelBackground = "#1e1e2e"
        purple.dark.parts[.accent] = "#cba6f7"
        store.importThemes([purple])
        #expect(await waitUntil { window.backgroundColor.hex == "#1e1e2e" })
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
    }
}
}
