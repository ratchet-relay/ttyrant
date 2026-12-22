import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct GitHubNoteTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("ttyrant-gh-note-\(UUID().uuidString)")
    private let url = "https://github.com/o/r/pull/7"

    /// Puts a `gh` that runs `script` in the folder the store looks in.
    private func install(_ script: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("gh")
        try "#!/bin/sh\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }

    private func wait(until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)
        while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done())
    }

    private func check(_ store: AgentStore) async throws {
        store.checkGitHub()
        try await wait { !store.isCheckingGitHub }
    }

    private func apply(_ json: String, to store: AgentStore) throws {
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
    }

    private func start(_ store: AgentStore) throws {
        try apply(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#, to: store)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"go","session_id":"s"}"#, to: store)
    }

    private func openPullRequest(_ store: AgentStore) throws {
        try apply(
            #"{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","tool_input":{"command":"gh pr create"},"tool_response":{"stdout":"\#(url)"}}"#,
            to: store)
    }

    private func note(_ store: AgentStore) throws -> GitHubCLI.Standing? {
        store.gitHubNote(for: try #require(store.roster["p"]))
    }

    @Test func aSessionWithAPullRequestSaysWhatKeepsItFromShowing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AgentStore(cli: GitHubCLI(places: [folder.path]))
        try start(store)
        try await check(store)
        #expect(store.gitHub == .missing)
        // Nothing to show, so nothing is missed.
        #expect(try note(store) == nil)
        try openPullRequest(store)
        #expect(try note(store) == .missing)

        try install("exit 4")
        try await check(store)
        #expect(try note(store) == .signedOut)

        // Signed in: the pull request is looked up at once, and replaces the note.
        try install(#"[ "$1" = api ] || echo '{"number":7,"state":"OPEN","url":"\#(url)","title":"T"}'"#)
        try await check(store)
        #expect(store.gitHub == .ready)
        #expect(try note(store) == nil)
        try await wait { store.pulls[url] != nil }
    }

    /// After a `/clear`, GitHub is still asked how the earlier session's
    /// pull request stands, and it does not become the new session's.
    @Test func aPullRequestFromBeforeAClearIsKeptCurrent() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        func answer(_ state: String) throws {
            try install(#"[ "$1" = api ] || echo '{"number":7,"state":"\#(state)","url":"\#(url)","title":"T"}'"#)
        }
        try answer("OPEN")
        let store = AgentStore(cli: GitHubCLI(places: [folder.path]))
        try start(store)
        try openPullRequest(store)
        try await wait { store.pulls[url] != nil }
        let open = store.pulls[url]

        try answer("MERGED")
        try apply(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s2"}"#, to: store)
        try await wait { store.pulls[url] != open }
        let agent = try #require(store.roster["p"])
        #expect(store.pulls[url] != nil)
        #expect(agent.pullRequests == [])
        #expect(agent.earlierPullRequests == [url])
    }

    @Test func aDismissedNoteStaysAwayUntilTheTroubleIsAnother() async throws {
        let suite = "ttyrant-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let first = AgentStore(defaults: defaults, cli: GitHubCLI(places: [folder.path]))
        try start(first)
        try openPullRequest(first)
        try await check(first)
        #expect(try note(first) == .missing)
        first.dismissGitHubNote()
        #expect(try note(first) == nil)

        // The next run remembers.
        let second = AgentStore(defaults: defaults, cli: GitHubCLI(places: [folder.path]))
        try start(second)
        try openPullRequest(second)
        try await check(second)
        #expect(second.gitHub == .missing)
        #expect(try note(second) == nil)

        try install("exit 4")
        try await check(second)
        #expect(try note(second) == .signedOut)
    }
}
