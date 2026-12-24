import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct IntegrationKeeperTests {
    /// Short: a socket's path must fit in `sun_path`.
    private let integration = ShellIntegration(
        root: URL(fileURLWithPath: "/tmp/ttyrant-keeper-\(UUID().uuidString.prefix(8))"))

    private func keeper(_ store: AgentStore) -> IntegrationKeeper {
        IntegrationKeeper(integration: integration) { [integration] in try store.listen(at: integration.agentSocket) }
    }

    /// Runs the hook script as Claude in pane `p` would.
    private func reportSession() throws {
        let process = Process()
        process.executableURL = integration.shimDirectory.appendingPathComponent("ttyrant-hook")
        process.environment = ["PATH": "/usr/bin:/bin", "TTYRANT_PANE_ID": "p"]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(
            Data(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#.utf8))
        try input.fileHandleForWriting.close()
    }

    private func settle(_ check: () -> Bool) async throws {
        for _ in 0..<150 where !check() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func aDeletedFolderComesBackAndClaudeIsHeard() async throws {
        defer { try? FileManager.default.removeItem(at: integration.root) }
        let store = AgentStore()
        let keeper = keeper(store)
        keeper.start()
        try FileManager.default.removeItem(at: integration.root)
        keeper.check()
        #expect(keeper.problem == nil)
        let environment = integration.environment(["PATH": "/bin"], shell: "/bin/zsh", paneID: "p")
        #expect(environment["PATH"] == "\(integration.shimDirectory.path):/bin")
        // Long enough for the old listener to be done with the path.
        try await Task.sleep(for: .milliseconds(200))
        try reportSession()
        try await settle { store.roster["p"] != nil }
        #expect(store.roster["p"]?.sessionID == "s")
    }

    @Test func aMissingSocketAloneIsOpenedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: integration.root) }
        let store = AgentStore()
        let keeper = keeper(store)
        keeper.start()
        try FileManager.default.removeItem(at: integration.agentSocket)
        keeper.check()
        #expect(keeper.problem == nil)
        try reportSession()
        try await settle { store.roster["p"] != nil }
        #expect(store.roster["p"] != nil)
    }

    @Test func aFolderThatCannotBeWrittenIsAProblemUntilItCan() throws {
        let manager = FileManager.default
        defer {
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: integration.root.path)
            try? manager.removeItem(at: integration.root)
        }
        try manager.createDirectory(at: integration.root, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: integration.root.path)
        let store = AgentStore()
        let keeper = keeper(store)
        keeper.check()
        let problem = try #require(keeper.problem)
        #expect(problem.contains("could not be written"))
        #expect(problem.contains("could not listen"))
        // A pane still gets an environment to start with.
        #expect(integration.environment(["PATH": "/bin"], shell: "/bin/zsh", paneID: "p")
            == ["PATH": "/bin", "TTYRANT_PANE_ID": "p"])

        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: integration.root.path)
        keeper.check()
        #expect(keeper.problem == nil)
    }
}
