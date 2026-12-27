import FakeGitHubAPI
import Foundation
import GitHubAPI
import os
import PluginKit
import Testing
@testable import github

@Suite struct PullRequestTests {
    private let url = "https://github.com/o/r/pull/7"

    private func find(_ pull: String) async throws -> PullRequest? {
        try await find(with: FakeGitHub(pulls: { _ in [pull] }).client())
    }

    private func find(_ url: String? = nil, with client: GitHubClient) async throws -> PullRequest? {
        let place = PullRequestPlace.url(url ?? self.url)
        return try await #require(PullRequestLookup(client: client).look(at: [place])[place]).get()
    }

    /// Check runs and commit statuses, as GitHub lists them.
    private static func commits(_ checks: String, next: String? = nil) -> String {
        let page = "{\"hasNextPage\":\(next != nil),\"endCursor\":\(next.map { "\"\($0)\"" } ?? "null")}"
        return "{\"nodes\":[{\"commit\":{\"statusCheckRollup\":{\"contexts\":{\"nodes\":[\(checks)],\"pageInfo\":\(page)}}}}]}"
    }

    @Test func readsWhatGitHubSays() async throws {
        let checks = """
            {"name":"build","conclusion":"SUCCESS","startedAt":"2026-12-24T20:56:37Z",
             "checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}},
            {"name":"scan","conclusion":"NEUTRAL","startedAt":null,"checkSuite":{"workflowRun":null}},
            {"context":"lint","state":"SUCCESS"}
            """
        let gitHub = FakeGitHub(pulls: { _ in
            [FakeGitHub.pull(7, title: "Hold a lost copy", with: [
                "reviewDecision": "\"APPROVED\"", "headRefOid": "\"abc\"", "commits": Self.commits(checks)])]
        })
        let pull = try #require(try await find(with: gitHub.client()))
        #expect(pull.number == 7)
        #expect(pull.title == "Hold a lost copy")
        #expect(pull.url == url)
        #expect(pull.state == .open)
        #expect(!pull.isDraft)
        #expect(pull.commit == "abc")
        #expect(pull.review == .approved)
        #expect(pull.checks == .passing)
        #expect(pull.ended == nil)
        #expect(pull.queue == nil)
        // One question for all of it.
        #expect(gitHub.requests.map(\.parts) == [[["owner": "o", "name": "r", "number": "7"]]])

        let ended = try #require(try await find(FakeGitHub.pull(7, "MERGED", with: ["closedAt": "\"1970-01-01T01:00:00Z\""])))
        #expect(ended.state == .merged)
        #expect(ended.ended == Date(timeIntervalSince1970: 3600))
        #expect(ended.checks == nil)
        #expect(ended.review == nil)
        #expect(try await find(FakeGitHub.pull(7, "ODD")) == nil)
        #expect(try await find("null") == nil)
    }

    @Test func checksThatDoNotFitInOneAnswerAreAskedFor() async throws {
        let passed = "{\"context\":\"a\",\"state\":\"SUCCESS\"}", failed = "{\"context\":\"b\",\"state\":\"FAILURE\"}"
        let gitHub = FakeGitHub { request in
            switch request.variables["after"] {
            case nil:
                let pull = FakeGitHub.pull(7, with: ["commits": Self.commits(passed, next: "1")])
                return FakeGitHub.batch(request) { _ in "{\"pullRequest\":\(pull)}" }
            case "1": return .init(body: "{\"data\":{\"node\":{\"commits\":\(Self.commits(passed, next: "2"))}}}")
            default: return .init(body: "{\"data\":{\"node\":{\"commits\":\(Self.commits(failed))}}}")
            }
        }
        #expect(try await find(with: gitHub.client())?.checks == .failing)
        #expect(gitHub.requests.count == 3)
    }

    @Test func whatIsNotThereIsNoneAndTroubleIsThrown() async throws {
        let missing = FakeGitHub("{\"data\":{\"p0\":null},\"errors\":[{\"path\":[\"p0\"],\"type\":\"NOT_FOUND\",\"message\":\"No\"}]}")
        #expect(try await find(with: missing.client()) == nil)
        await #expect(throws: GitHubError.unreachable) {
            try await find(with: FakeGitHub { _ in .init(isOffline: true) }.client())
        }
        await #expect(throws: GitHubError.signedOut) {
            try await find(with: missing.client { nil })
        }
        // Not asked of GitHub at all.
        #expect(try await find("https://example.com/o/r/pull/7", with: missing.client { nil }) == nil)
    }

    private func run(_ outcome: String?, at started: String? = nil, of name: String = "label", in workflow: String = "Labels") -> CheckRun {
        .init(workflow: workflow, name: name, started: started, outcome: outcome)
    }

    @Test func oneFailedCheckFailsThemAllAndOneUnfinishedKeepsThemRunning() {
        let passed = run("SUCCESS", of: "a"), skipped = run("SKIPPED", of: "b"), failed = run("FAILURE", of: "c")
        let going = run(nil, of: "d"), pending = run("PENDING", of: "e")
        #expect(CheckRun.taken(together: []) == nil)
        #expect(CheckRun.taken(together: [passed, skipped]) == .passing)
        #expect(CheckRun.taken(together: [passed, going]) == .running)
        #expect(CheckRun.taken(together: [pending]) == .running)
        #expect(CheckRun.taken(together: [going, failed, passed]) == .failing)
    }

    @Test func onlyTheNewestRunOfACheckCounts() {
        let canceled = run("CANCELLED", at: "2026-12-24T20:56:37Z")
        let passed = run("SUCCESS", at: "2026-12-24T20:56:44Z")
        #expect(CheckRun.taken(together: [canceled, passed]) == .passing)
        #expect(CheckRun.taken(together: [passed, canceled]) == .passing)
        #expect(CheckRun.taken(together: [run("FAILURE", at: "2026-12-24T20:56:37Z"), passed]) == .passing)

        // The newest one was canceled or failed itself.
        #expect(CheckRun.taken(together: [passed, run("CANCELLED", at: "2026-12-24T20:57:00Z")]) == .failing)
        #expect(CheckRun.taken(together: [passed, run("FAILURE", at: "2026-12-24T20:57:00Z")]) == .failing)

        // Another check, by its name or its workflow, is not replaced.
        #expect(CheckRun.taken(together: [run("FAILURE", at: "2026-12-24T20:56:37Z", of: "test"), passed]) == .failing)
        #expect(CheckRun.taken(together: [run("FAILURE", at: "2026-12-24T20:56:37Z", in: "CI"), passed]) == .failing)
    }

    @Test func aRunThatHasNotStartedIsTheNewest() {
        let failed = run("FAILURE", at: "2026-12-24T20:56:37Z")
        #expect(CheckRun.taken(together: [run(nil), failed]) == .running)
        #expect(CheckRun.taken(together: [failed, run(nil)]) == .running)
    }

    private func queued(_ entry: String, _ state: String = "OPEN", isDraft: Bool = false) async throws -> PullRequest.QueueEntry? {
        try #require(try await find(FakeGitHub.pull(
            7, state, with: ["isInMergeQueue": "true", "mergeQueueEntry": entry, "isDraft": "\(isDraft)"]))).queue
    }

    @Test func readsAPlaceInTheMergeQueue() async throws {
        let waiting = try #require(try await queued(
            #"{"position":2,"state":"AWAITING_CHECKS","headCommit":{"statusCheckRollup":{"state":"PENDING"}}}"#))
        #expect(waiting.position == 2)
        #expect(!waiting.isUnmergeable)
        #expect(waiting.checks == .running)

        let refused = try #require(try await queued(
            #"{"position":1,"state":"UNMERGEABLE","headCommit":{"statusCheckRollup":{"state":"FAILURE"}}}"#))
        #expect(refused.isUnmergeable)
        #expect(refused.checks == .failing)

        // Just joined: the queue has not made its commit yet.
        let new = #"{"position":3,"state":"QUEUED","headCommit":null}"#
        #expect(try #require(try await queued(new)).checks == nil)

        #expect(try await queued(new, isDraft: true) == nil)
        #expect(try await queued(new, "MERGED") == nil)
    }

    @Test func aRemovalFromTheQueueIsNamedUnlessItWasMerged() async throws {
        func removal(_ reason: String, _ state: String = "OPEN") async throws -> String? {
            try await find(FakeGitHub.pull(
                7, state, with: ["timelineItems": "{\"nodes\":[{\"id\":\"R1\",\"reason\":\"\(reason)\"}]}"]))?.queueRemoval
        }
        #expect(try await removal("failed_checks") == "R1")
        #expect(try await removal("merged") == nil)
        #expect(try await removal("failed_checks", "MERGED") == nil)
        #expect(try await find(FakeGitHub.pull(7, with: ["timelineItems": "{\"nodes\":[]}"]))?.queueRemoval == nil)
    }
}
