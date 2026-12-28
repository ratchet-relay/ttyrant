import FakeGitHubAPI
import Foundation
import os
import Testing
import PluginKit
import TTYrantKit
@testable import github
@testable import TTYrantUI

@MainActor
@Suite(.serialized) struct SignInNoteTests {
    private let url = "https://github.com/o/r/pull/7"

    private let state = OSAllocatedUnfairLock(initialState: "OPEN")
    private let token = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// What the sign-in says of why there is no token: each test's own.
    private let lack = OSAllocatedUnfairLock<GitHubAccess.Lack?>(initialState: nil)

    private func store(defaults: UserDefaults? = nil) -> AgentStore {
        let gitHub = FakeGitHub(pulls: { [state] _ in [FakeGitHub.pull(7, state.withLock { $0 })] })
        let store = AgentStore(defaults: defaults)
        store.connect(gitHub.client { [token] in token.withLock { $0 } }, lack: { [lack] in lack.withLock { $0 } })
        return store
    }

    private func wait(until done: () throws -> Bool) async throws {
        try #require(await waitUntil(done))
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

    /// What the plugin says of the sign-in it lacks, where the user would miss a pull request for it.
    private func note(_ store: AgentStore) throws -> PullRequestReport.Trouble? {
        store.signInNote(for: try #require(store.roster["p"]))
    }

    /// The words are the plugin's own, with the command it gives to copy.
    @Test func aSessionWithAPullRequestSaysWhatKeepsItFromShowing() async throws {
        lack.withLock { $0 = .init(message: "Sign in somewhere:", command: "gh auth login") }
        let store = store()
        try start(store)
        // Nothing to show, so nothing is missed.
        #expect(try note(store) == nil)
        try openPullRequest(store)
        try await wait { try note(store) != nil }
        #expect(try note(store)?.message == "Sign in somewhere:")
        #expect(try note(store)?.command == "gh auth login")

        // Signed in: the pull request is looked up at once, and replaces the note.
        token.withLock { $0 = "ours" }
        store.signInChanged()
        try await wait { store.pulls[url] != nil }
        #expect(try note(store) == nil)
    }

    /// After a `/clear`, GitHub is still asked how the earlier session's
    /// pull request stands, and it does not become the new session's.
    @Test func aPullRequestFromBeforeAClearIsKeptCurrent() async throws {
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
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = store(defaults: defaults)
        try start(first)
        try openPullRequest(first)
        try await wait { try note(first) != nil }
        first.dismissSignInNote(try #require(try note(first)))
        #expect(try note(first) == nil)

        // The next run remembers.
        let second = store(defaults: defaults)
        try start(second)
        try openPullRequest(second)
        try await wait { second.pulls[url] == nil && !second.isAskingGit }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try note(second) == nil)

        // Other trouble with the sign-in is news.
        lack.withLock { $0 = .init(message: "The sign-in has expired.") }
        second.signInChanged()
        try await wait { try note(second)?.message == "The sign-in has expired." }
    }

    /// Dismissed, then signed in to in a later run, which never saw the trouble: the next
    /// time the sign-in is wanting, the same words are news again.
    @Test func aDismissedNoteComesBackOnceTheTroubleHasEndedInALaterRun() async throws {
        let suite = "ttyrant-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = store(defaults: defaults)
        try start(first)
        try openPullRequest(first)
        try await wait { try note(first) != nil }
        first.dismissSignInNote(try #require(try note(first)))
        #expect(try note(first) == nil)

        token.withLock { $0 = "ours" }
        let second = store(defaults: defaults)
        try start(second)
        try openPullRequest(second)
        try await wait { second.pulls[url] != nil }

        token.withLock { $0 = nil }
        second.signInChanged()
        try await wait { try note(second) != nil }
    }

    /// A session that a `/clear` ended while it wanted a sign-in is not wanting one any more.
    @Test func aDismissedNoteComesBackAfterTheSessionThatSawItIsGone() async throws {
        let store = store()
        try start(store)
        try openPullRequest(store)
        try await wait { try note(store) != nil }
        store.dismissSignInNote(try #require(try note(store)))
        try apply(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s2"}"#, to: store)

        token.withLock { $0 = "ours" }
        store.signInChanged()
        try await wait { store.pulls[url] != nil }

        token.withLock { $0 = nil }
        store.signInChanged()
        try await wait { try note(store) != nil }
    }

    /// Signing out takes nothing off the list, and is said at once.
    @Test func signedOutThePullRequestsStayWithTheNote() async throws {
        token.withLock { $0 = "ours" }
        let store = store()
        try start(store)
        try openPullRequest(store)
        try await wait { store.pulls[url] != nil }
        #expect(try note(store) == nil)

        token.withLock { $0 = nil }
        store.signInChanged()
        try await wait { try note(store) != nil }
        #expect(store.pulls[url]?.number == 7)
        store.dismissSignInNote(try #require(try note(store)))
        #expect(try note(store) == nil)
        #expect(store.pulls[url]?.number == 7)
    }

    /// What was dismissed before the names were neutral is read once, under its old name, and
    /// is then kept under the new one only.
    @Test func whatAnEarlierBuildDismissedStaysDismissed() async throws {
        let suite = "ttyrant-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["An owner of o has to approve TTYrant on GitHub."], forKey: "dismissedGitHubRefusals")
        defaults.set("missing", forKey: "dismissedGitHubNote")
        _ = AgentStore(defaults: defaults)
        #expect(defaults.stringArray(forKey: "dismissedPullRequestTroubles") == ["An owner of o has to approve TTYrant on GitHub."])
        #expect(defaults.object(forKey: "dismissedGitHubRefusals") == nil)
        #expect(defaults.object(forKey: "dismissedGitHubNote") == nil)
        // Not read again: what is dismissed since is not written over.
        defaults.set(["Later"], forKey: "dismissedPullRequestTroubles")
        defaults.set(["Old"], forKey: "dismissedGitHubRefusals")
        _ = AgentStore(defaults: defaults)
        #expect(defaults.stringArray(forKey: "dismissedPullRequestTroubles") == ["Later"])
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
        let store = AgentStore(defaults: defaults)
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
        store.signInChanged()
        try await wait { store.pulls[url] != nil }
        #expect(try refusals(store).isEmpty)

        // Kept out again, it stays beside the note.
        reply.withLock { $0 = Self.refused }
        store.signInChanged()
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
            store.signInChanged()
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
        #expect(defaults.stringArray(forKey: "dismissedPullRequestTroubles")?.count == 1)
        let (second, gitHub) = store(defaults: defaults, reply)
        try start(second)
        try openPullRequest(second)
        for count in 1...2 {
            try await wait { gitHub.requests.count >= count }
            second.signInChanged()
        }
        #expect(try refusals(second).isEmpty)

        reply.withLock { $0 = Self.found }
        first.signInChanged()
        try await wait { first.pulls[url] != nil }
        reply.withLock { $0 = Self.refused }
        first.signInChanged()
        try await wait { try !refusals(first).isEmpty }
    }
}
