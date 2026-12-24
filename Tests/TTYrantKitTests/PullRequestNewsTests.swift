import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PullRequestNewsTests {
    private func pull(
        _ state: PullRequest.State = .open, checks: PullRequest.Checks? = nil, commit: String = "a", removal: String? = nil
    ) throws -> PullRequest {
        var pull = try #require(PullRequest(json: Data(
            #"{"number":7,"title":"Ignore the user","state":"\#(state.rawValue)","headRefOid":"\#(commit)","url":"https://github.com/o/r/pull/7"}"#.utf8)))
        pull.checks = checks
        pull.queueRemoval = removal
        return pull
    }

    @Test func anEndIsToldOnce() throws {
        var told = PullRequestNews.Told()
        #expect(told.take(try pull()) == [])
        #expect(told.take(try pull(.merged)) == [.merged])
        #expect(told.take(try pull(.merged)) == [])

        told = .init()
        #expect(told.take(try pull(.closed)) == [.closed])
        #expect(told.take(try pull(.closed)) == [])
        // Opened again, it can end again.
        #expect(told.take(try pull()) == [])
        #expect(told.take(try pull(.merged)) == [.merged])
    }

    @Test func failedChecksAreToldOnceForEachRun() throws {
        var told = PullRequestNews.Told()
        #expect(told.take(try pull(checks: .running)) == [])
        #expect(told.take(try pull(checks: .failing)) == [.checksFailed])
        #expect(told.take(try pull(checks: .failing)) == [])
        // A new commit that failed between two looks.
        #expect(told.take(try pull(checks: .failing, commit: "b")) == [.checksFailed])
        // The same commit's checks, run again.
        #expect(told.take(try pull(checks: .running, commit: "b")) == [])
        #expect(told.take(try pull(checks: .failing, commit: "b")) == [.checksFailed])
    }

    @Test func eachRemovalFromTheQueueIsToldOnce() throws {
        var told = PullRequestNews.Told()
        #expect(told.take(try pull(removal: "1")) == [.leftQueue])
        #expect(told.take(try pull(removal: "1")) == [])
        // An answer that could not be had is not a change.
        #expect(told.take(try pull()) == [])
        #expect(told.take(try pull(removal: "1")) == [])
        #expect(told.take(try pull(removal: "2")) == [.leftQueue])
    }

    @Test func aRemovalIsReadFromGitHubsAnswer() {
        func removal(_ reason: String, state: String = "OPEN") -> String? {
            PullRequest.QueueEntry.removal(json: Data(
                #"{"data":{"resource":{"state":"\#(state)","isInMergeQueue":false,"timelineItems":{"nodes":[{"id":"R1","reason":"\#(reason)"}]}}}}"#.utf8))
        }
        #expect(removal("failed_checks") == "R1")
        #expect(removal("merged") == nil)
        #expect(removal("failed_checks", state: "MERGED") == nil)
        #expect(PullRequest.QueueEntry.removal(json: Data(
            #"{"data":{"resource":{"state":"OPEN","timelineItems":{"nodes":[]}}}}"#.utf8)) == nil)
    }

    @Test func theTurnItLeadsToIsNamedAfterTheNews() throws {
        let message = PullRequestNews.message([
            .init(number: 7, event: .merged), .init(number: 8, event: .checksFailed),
        ])
        // As Claude Code 2.1.358 gives it to UserPromptSubmit.
        let prompt = "<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\n<system-reminder>\nStop hook blocking error from command \"Stop\": \(message)\n\n</system-reminder>"
        var event = AgentEvent(paneID: "p", name: "UserPromptSubmit")
        event.prompt = "fix it"
        var roster = AgentRoster()
        roster.apply(event)
        event.prompt = prompt
        roster.apply(event)
        #expect(roster["p"]?.prompt == "fix it")
        #expect(roster["p"]?.turns.last?.prompt == "Pull request 7 was merged.\nPull request 8 has failing checks.")
        // The user quoting it is the user.
        #expect(PullRequestNews.lines(in: message) == nil)
    }
}
