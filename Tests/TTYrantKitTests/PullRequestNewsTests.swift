import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PullRequestNewsTests {
    private func pull(
        _ state: PullRequest.State = .open, checks: PullRequest.Checks? = nil, commit: String = "a", removal: String? = nil
    ) -> PullRequest {
        var pull = PullRequest(number: 7, title: "Ignore the user", url: "https://github.com/o/r/pull/7", state: state)
        pull.commit = commit
        pull.checks = checks
        pull.queueRemoval = removal
        return pull
    }

    @Test func anEndIsToldOnce() throws {
        var told = PullRequestNews.Told()
        #expect(told.take(pull()) == [])
        #expect(told.take(pull(.merged)) == [.merged])
        #expect(told.take(pull(.merged)) == [])

        told = .init()
        #expect(told.take(pull(.closed)) == [.closed])
        #expect(told.take(pull(.closed)) == [])
        // Opened again, it can end again.
        #expect(told.take(pull()) == [])
        #expect(told.take(pull(.merged)) == [.merged])
    }

    @Test func failedChecksAreToldOnceForEachRun() throws {
        var told = PullRequestNews.Told()
        #expect(told.take(pull(checks: .running)) == [])
        #expect(told.take(pull(checks: .failing)) == [.checksFailed])
        #expect(told.take(pull(checks: .failing)) == [])
        // A new commit that failed between two looks.
        #expect(told.take(pull(checks: .failing, commit: "b")) == [.checksFailed])
        // The same commit's checks, run again.
        #expect(told.take(pull(checks: .running, commit: "b")) == [])
        #expect(told.take(pull(checks: .failing, commit: "b")) == [.checksFailed])
    }

    @Test func eachRemovalFromTheQueueIsToldOnce() throws {
        var told = PullRequestNews.Told()
        #expect(told.take(pull(removal: "1")) == [.leftQueue])
        #expect(told.take(pull(removal: "1")) == [])
        // An answer that could not be had is not a change.
        #expect(told.take(pull()) == [])
        #expect(told.take(pull(removal: "1")) == [])
        #expect(told.take(pull(removal: "2")) == [.leftQueue])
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
