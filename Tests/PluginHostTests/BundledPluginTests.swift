import Foundation
import PluginKit
import Testing
@testable import PluginHost

private final class Here {}

@Suite(.endsWhenStuck) struct BundledPluginTests {
    /// The program built for the app, with the manifest it ships with.
    @Test(arguments: BundledPlugins.ids) func answersTheGreetingAsItsManifestSays(_ id: String) async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let built = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
        let plugin = try Plugin(folder: root.appendingPathComponent("Plugins/\(id)"), programFolder: built)
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bundled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }

        let connection = PluginConnection(plugin, dataFolder: data, appVersion: "0.0.0")
        defer { connection.stop() }
        let role = try #require(plugin.manifest.provides.keys.first)
        let unheard = PluginMethod(role: role, name: "no-such-method")
        #expect(
            await failure { try await connection.call(unheard) }
                == .refused(code: PluginMessage.methodNotFoundCode, message: "There is no method \(role)/no-such-method."))

        // The version is in the program too; the two must not drift apart.
        let source = try String(contentsOf: plugin.folder.appendingPathComponent("main.swift"), encoding: .utf8)
        #expect(source.contains("id: \"\(id)\", version: \"\(plugin.manifest.version)\""))
    }
}
