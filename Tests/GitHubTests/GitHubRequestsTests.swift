import FakeGitHubAPI
import Foundation
import os
import PluginKit
import Testing
@testable import GitHubAPI
@testable import github

/// What is counted of what goes to GitHub, and for what.
@Suite(.timeLimit(.minutes(1))) struct GitHubRequestsTests {
    private let counter = RequestCounter()

    private func client(_ gitHub: FakeGitHub, fallback: String? = nil) -> GitHubClient {
        gitHub.client(fallback: fallback, budget: GitHubBudget(), log: RequestLog(counter: counter))
    }

    @Test func eachIsCountedByWhatItIsForAlsoThoseThatFail() async throws {
        let gitHub = FakeGitHub { _ in .init(isOffline: true) }
        let client = client(gitHub)
        _ = try await GitHubIssues(client: client).find("o/r#1", in: nil)
        let lookup = PullRequestLookup(client: client)
        let branch = PullRequestPlace.branch(.init(base: .init(owner: "o", name: "r"), head: .branch("b", owner: nil)))
        for places in [[branch], [.url("https://github.com/o/r/pull/1")], [branch, .url("https://github.com/o/r/pull/1")]] {
            _ = try? await lookup.look(at: places)
        }
        #expect(counter.usage.sinceStart == 4 && gitHub.requests.count == 4)
        #expect(counter.usage.purposes == [
            .init(name: "Updating pull requests", count: 2), .init(name: "Finding pull requests for branches", count: 1), .init(name: "Reading and changing tickets", count: 1),
        ])
    }

    @Test func theSignInsAreCountedApartWithWhatIsLeftOfEach() async throws {
        let reset = (Date().timeIntervalSince1970 + 1800).rounded()
        let gitHub = FakeGitHub { request in
            let isCLI = request.token == "gh"
            let headers = [
                "X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": isCLI ? "100" : "4000", "X-RateLimit-Reset": "\(Int(reset))",
            ]
            if request.body.contains("viewer {") { return .init(headers: headers, body: "{\"data\":{\"viewer\":{\"id\":\"u\"}}}") }
            return isCLI
                ? .init(headers: headers, body: "{\"data\":{\"repository\":null}}")
                : .init(status: 403, headers: headers, body: "{\"message\":\"Resource protected by organization SAML enforcement.\"}")
        }
        _ = try await GitHubIssues(client: client(gitHub, fallback: "gh")).find("acme/r#1", in: nil)
        let usage = counter.usage
        // The issue with each of them, and whose each of them is.
        #expect(usage.purposes == [.init(name: "Reading and changing tickets", count: 2), .init(name: "Verifying the sign-in", count: 2)])
        #expect(usage.accounts.map(\.name) == RequestLog.names.sorted())
        #expect(usage.accounts.map(\.lastHour) == [2, 2])
        #expect(usage.accounts.map(\.quota?.remaining) == [100, 4000])
        #expect(usage.accounts.allSatisfy { $0.quota?.resets == reset && $0.quota?.unit == "points" })
    }
}
