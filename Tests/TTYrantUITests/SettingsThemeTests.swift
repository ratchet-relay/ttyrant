import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The Settings window is light or dark as the theme is, whatever macOS is set to.
@MainActor
@Suite struct SettingsThemeTests {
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
}
