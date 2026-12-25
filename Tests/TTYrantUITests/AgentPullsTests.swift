import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

/// Where the detail panel puts a pull request: with the session's, those
/// from before a `/clear`, or the branch's, and never in two of them.
@Suite struct AgentPullsTests {
    private func pull(_ number: Int, title: String = "T") -> PullRequest {
        PullRequest(number: number, title: title, url: url(number), state: .open)
    }

    private func url(_ number: Int) -> String { "https://github.com/o/r/pull/\(number)" }

    @Test func theBranchsIsApartFromTheSessions() throws {
        let pulls = AgentPulls(session: [url(1)], earlier: [url(2)], branch: pull(3), known: [
            url(1): pull(1), url(2): pull(2),
        ])
        #expect(pulls.session.map(\.number) == [1])
        #expect(pulls.earlier.map(\.number) == [2])
        #expect(pulls.branch?.number == 3)
    }

    @Test func theBranchsAloneIsShown() throws {
        let pulls = AgentPulls(session: [], earlier: [], branch: pull(3), known: [:])
        #expect(pulls.branch?.number == 3)
        #expect(!pulls.isEmpty)
        #expect(AgentPulls(session: [], earlier: [], branch: nil, known: [:]).isEmpty)
    }

    @Test func oneTheSessionWorkedOnIsOnlyInItsList() throws {
        let pulls = AgentPulls(
            session: [url(3)], earlier: [], branch: pull(3), known: [url(3): pull(3, title: "Known")])
        #expect(pulls.session.map(\.title) == ["Known"])
        #expect(pulls.branch == nil)
    }

    @Test func oneFromBeforeAClearIsOnlyThere() throws {
        let pulls = AgentPulls(session: [], earlier: [url(3)], branch: pull(3), known: [url(3): pull(3)])
        #expect(pulls.earlier.map(\.number) == [3])
        #expect(pulls.branch == nil)
    }

    /// A session read from disk lists it before GitHub is asked about it.
    @Test func theBranchsFillsInUntilTheListIsKnown() throws {
        let pulls = AgentPulls(session: [url(1), url(3)], earlier: [], branch: pull(3), known: [:])
        #expect(pulls.session.map(\.number) == [3])
        #expect(pulls.branch == nil)
    }
}
