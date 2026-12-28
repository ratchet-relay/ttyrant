import Foundation
import os
import PluginKit
import Testing
@testable import jira

/// What is counted of what goes to Jira, and when Jira is left alone.
@Suite(.timeLimit(.minutes(1))) struct JiraRequestsTests {
    private static let settings: JSON = ["site": "example.atlassian.net", "email": "dana@example.com", "token": "secret"]

    @Test func everyRequestIsCountedAlsoTheSignInsAndThoseThatFail() async throws {
        let isOffline = OSAllocatedUnfairLock(initialState: false)
        let jira = FakeJira { _ in isOffline.withLock { $0 } ? .init(isOffline: true) : nil }
        let counter = RequestCounter()
        let tickets = JiraTickets(client: jira.client(counter: counter), signIn: JiraSignIn(Self.settings))
        // The site and whose token it is; then the ticket, which is not there, and whether the sign-in still is.
        _ = try await tickets.find("PROJ-7")
        isOffline.withLock { $0 = true }
        _ = try await tickets.find("PROJ-7")
        _ = try? await tickets.blanks()
        #expect(counter.usage.sinceStart == jira.requests.count)
        #expect(counter.usage.purposes == [.init(name: "Verifying the sign-in", count: 4), .init(name: "Reading and changing tickets", count: 2), .init(name: "Listing projects", count: 1)])
        #expect(counter.usage.accounts.isEmpty)
    }

    @Test func jiraIsLeftAloneForAsLongAsItSays() async throws {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000_000))
        let isLimited = OSAllocatedUnfairLock(initialState: true)
        let jira = FakeJira { request in
            request.path.contains("/issue/") && isLimited.withLock { $0 } ? .init(status: 429, retryAfter: "40") : nil
        }
        let tickets = JiraTickets(client: jira.client { now.withLock { $0 } }, signIn: JiraSignIn(Self.settings))
        #expect(try await tickets.find("PROJ-7").standing?.retryAfter == 40)
        let count = jira.requests.count
        now.withLock { $0 += 10 }
        let standing = try #require(try await tickets.find("PROJ-7").standing)
        #expect(standing.state == .unreachable && standing.retryAfter == 30)
        #expect(jira.requests.count == count)
        now.withLock { $0 += 30 }
        isLimited.withLock { $0 = false }
        #expect(try await tickets.find("PROJ-7") == TicketAnswer())
        #expect(jira.requests.count > count)
    }

    @Test func theProjectsAreNotReadAgainWhenNothingIsToBeAskedUnasked() {
        let counter = RequestCounter()
        #expect(!Jira.asksNothingUnasked([:], counter))
        #expect(Jira.asksNothingUnasked(["automatic": false], counter))
        counter.count("Tickets")
        counter.set(limit: 1)
        #expect(Jira.asksNothingUnasked([:], counter))
    }

    @Test func theSettingsAreThePace() {
        #expect(Jira.pace([:]) == TicketDesk.Pace() && Jira.limit([:]) == nil)
        let pace = Jira.pace(["automatic": false, "followAgents": false, "ticketMinutes": 2])
        #expect(!pace.isAutomatic && !pace.followsAgents && pace.shown == 120)
        #expect(Jira.limit(["hourlyLimit": 100]) == 100)
    }
}
