import FakeGitHubAPI
import Foundation
import GitHubAPI
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct GitHubNoteTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("ttyrant-gh-note-\(UUID().uuidString)")
    private let url = "https://github.com/o/r/pull/7"

    private let state = OSAllocatedUnfairLock(initialState: "OPEN")
    private let token = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Puts a `gh` that runs `script` in the folder the store looks in.
    private func install(_ script: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("gh")
        try "#!/bin/sh\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }

    private func store(defaults: UserDefaults? = nil) -> AgentStore {
        let gitHub = FakeGitHub(pulls: { [state] _ in [FakeGitHub.pull(7, state.withLock { $0 })] })
        return AgentStore(
            defaults: defaults, client: gitHub.client { [token] in token.withLock { $0 } },
            cli: GitHubCLI(places: [folder.path]))
    }

    private func wait(until done: () throws -> Bool) async throws {
        try #require(await waitUntil(done))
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
        let store = store()
        try start(store)
        try await check(store)
        #expect(store.gitHub == .missing)
        // Nothing to show, so nothing is missed.
        #expect(try note(store) == nil)
        try openPullRequest(store)
        try await wait { try note(store) == .missing }

        try install("exit 4")
        try await check(store)
        #expect(try note(store) == .signedOut)

        // Signed in: the pull request is looked up at once, and replaces the note.
        try install("exit 0")
        token.withLock { $0 = "from-gh" }
        try await check(store)
        #expect(store.gitHub == .ready)
        try await wait { store.pulls[url] != nil }
        #expect(try note(store) == nil)
    }

    @Test func signingInToGitHubIsEnoughWithoutTheGitHubCLI() async throws {
        let store = store()
        try start(store)
        try openPullRequest(store)
        try await check(store)
        try await wait { try note(store) == .missing }
        token.withLock { $0 = "ours" }
        store.signInChanged()
        try await wait { store.pulls[url] != nil }
        #expect(store.gitHub == .missing)
        #expect(try note(store) == nil)
    }

    /// The GitHub CLI's sign-in does not take the place of an expired one.
    @Test func anExpiredSignInIsSaidWhereItCanBeRenewed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install("exit 0")
        let store = store()
        try start(store)
        try openPullRequest(store)
        try await check(store)
        store.showSignIn = {}
        try await wait { try note(store) == .ready }
        store.showSignIn = nil
        #expect(try note(store) == nil)
    }

    /// After a `/clear`, GitHub is still asked how the earlier session's
    /// pull request stands, and it does not become the new session's.
    @Test func aPullRequestFromBeforeAClearIsKeptCurrent() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        token.withLock { $0 = "token" }
        let store = store()
        try start(store)
        try openPullRequest(store)
        try await wait { store.pulls[url] != nil }
        let open = store.pulls[url]

        state.withLock { $0 = "MERGED" }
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
        let first = store(defaults: defaults)
        try start(first)
        try openPullRequest(first)
        try await check(first)
        try await wait { try note(first) == .missing }
        first.dismissGitHubNote()
        #expect(try note(first) == nil)

        // The next run remembers.
        let second = store(defaults: defaults)
        try start(second)
        try openPullRequest(second)
        try await check(second)
        #expect(second.gitHub == .missing)
        #expect(try note(second) == nil)

        try install("exit 4")
        try await check(second)
        try await wait { try note(second) == .signedOut }
    }
}
