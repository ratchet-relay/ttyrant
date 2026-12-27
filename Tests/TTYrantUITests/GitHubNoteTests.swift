import FakeGitHubAPI
import Foundation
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
        let store = AgentStore(defaults: defaults, cli: GitHubCLI(places: [folder.path]))
        store.connect(gitHub.client { [token] in token.withLock { $0 } })
        return store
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
        store.onCLIReady()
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

    /// Signing out takes nothing off the list, and is said at once.
    @Test func signedOutThePullRequestsStayWithTheNote() async throws {
        token.withLock { $0 = "ours" }
        let store = store()
        store.showSignIn = {}
        try await check(store)
        try start(store)
        try openPullRequest(store)
        try await wait { store.pulls[url] != nil }
        #expect(try note(store) == nil)

        token.withLock { $0 = nil }
        store.onCLIReady()
        try await wait { try note(store) == .missing }
        #expect(store.pulls[url]?.number == 7)
        store.dismissGitHubNote()
        #expect(try note(store) == nil)
        #expect(store.pulls[url]?.number == 7)
    }

    // MARK: Organizations that refuse TTYrant

    private nonisolated static let refused = FakeGitHub.Reply(
        headers: ["X-OAuth-Client-Id": "Ov23abc"],
        body: """
            {"data":{"p0":null},"errors":[{"path":["p0"],"type":"FORBIDDEN","message":"Although you appear to have the \
            correct authorization credentials, the `o` organization has enabled OAuth App access restrictions."}]}
            """)
    private nonisolated static let found = FakeGitHub.Reply(body: "{\"data\":{\"p0\":{\"pullRequest\":\(FakeGitHub.pull(7))}}}")

    private func store(defaults: UserDefaults? = nil, _ reply: OSAllocatedUnfairLock<FakeGitHub.Reply>) -> (AgentStore, FakeGitHub) {
        let gitHub = FakeGitHub { _ in reply.withLock { $0 } }
        let store = AgentStore(defaults: defaults, cli: GitHubCLI(places: [folder.path]))
        store.connect(gitHub.client())
        return (store, gitHub)
    }

    private func refusals(_ store: AgentStore) throws -> [PullRequestRefusal] {
        store.pullRefusals(for: try #require(store.roster["p"]))
    }

    @Test func anOrganizationThatRefusesIsSaidWithItsPage() async throws {
        let reply = OSAllocatedUnfairLock(initialState: Self.refused)
        let (store, _) = store(reply)
        try start(store)
        #expect(try refusals(store).isEmpty)
        try openPullRequest(store)
        try await wait { try !refusals(store).isEmpty }
        let refusal = try #require(try refusals(store).first)
        #expect(refusal.message == "Can’t check PR 7 in o/r. An owner of o has to approve TTYrant on GitHub.")
        #expect(refusal.trouble.url == "https://github.com/settings/connections/applications/Ov23abc")
        #expect(try note(store) == nil)

        // Let in, the pull request takes the note's place.
        reply.withLock { $0 = Self.found }
        store.onCLIReady()
        try await wait { store.pulls[url] != nil }
        #expect(try refusals(store).isEmpty)

        // Kept out again, it stays beside the note.
        reply.withLock { $0 = Self.refused }
        store.onCLIReady()
        try await wait { try !refusals(store).isEmpty }
        #expect(store.pulls[url]?.number == 7)

        // Removed from the list, it is not missed.
        store.remove(pullRequest: url, earlier: false, paneID: "p")
        #expect(try refusals(store).isEmpty)
    }

    @Test func aRefusalNamesWhatIsMissed() {
        func message(_ need: String, _ paths: String...) -> String {
            PullRequestRefusal(
                trouble: .init(.refused, need, owner: "acme"),
                missed: paths.map {
                    .init(url: "https://github.com/acme/\($0)", owner: "acme", repository: "acme/\($0.prefix { $0 != "/" })")
                }).message
        }
        let approve = "An owner of acme has to approve TTYrant."
        #expect(message(approve, "app/pull/12") == "Can’t check PR 12 in acme/app. " + approve)
        #expect(message(approve, "app/pull/15", "app/pull/12") == "Can’t check PRs 12 and 15 in acme/app. " + approve)
        #expect(message(approve, "app/pull/12", "site/pull/3") == "Can’t check PRs 3 and 12 in acme. " + approve)
        #expect(
            message(approve) == "Can’t check acme for this session’s pull requests. " + approve)
    }

    @Test func theSignInNoteSaysWhatItIsForBesideListedPullRequests() {
        #expect(GitHubNote.text(.missing, canSignIn: true, hasPulls: false) == "Sign in to GitHub to see pull requests.")
        #expect(GitHubNote.text(.missing, canSignIn: true, hasPulls: true) == "Sign in to GitHub to keep pull requests up to date.")
        #expect(
            GitHubNote.text(.signedOut, canSignIn: false, hasPulls: true)
                == "Sign in to the GitHub CLI to keep pull requests up to date:")
    }

    @Test func aRefusalOutlastsTroubleOnTheWay() async throws {
        let reply = OSAllocatedUnfairLock(initialState: Self.refused)
        let (store, gitHub) = store(reply)
        try start(store)
        try openPullRequest(store)
        try await wait { try !refusals(store).isEmpty }
        reply.withLock { $0 = .init(isOffline: true) }
        // The second look starts once the first has been taken in.
        for _ in 0..<2 {
            let asked = gitHub.requests.count
            store.onCLIReady()
            try await wait { gitHub.requests.count > asked }
        }
        #expect(try refusals(store).count == 1)
    }

    @Test func aDismissedRefusalStaysAwayUntilItComesBack() async throws {
        let suite = "ttyrant-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reply = OSAllocatedUnfairLock(initialState: Self.refused)
        let (first, _) = store(defaults: defaults, reply)
        try start(first)
        try openPullRequest(first)
        try await wait { try !refusals(first).isEmpty }
        first.dismiss(try #require(try refusals(first).first))
        #expect(try refusals(first).isEmpty)

        // The next run remembers.
        #expect(defaults.stringArray(forKey: "dismissedGitHubRefusals")?.count == 1)
        let (second, gitHub) = store(defaults: defaults, reply)
        try start(second)
        try openPullRequest(second)
        for count in 1...2 {
            try await wait { gitHub.requests.count >= count }
            second.onCLIReady()
        }
        #expect(try refusals(second).isEmpty)

        reply.withLock { $0 = Self.found }
        first.onCLIReady()
        try await wait { first.pulls[url] != nil }
        reply.withLock { $0 = Self.refused }
        first.onCLIReady()
        try await wait { try !refusals(first).isEmpty }
    }
}
