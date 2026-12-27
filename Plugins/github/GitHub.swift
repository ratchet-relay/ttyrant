import Foundation
import GitHubAPI
import os
import PluginKit

/// What the plugin has for as long as it runs: one way to ask GitHub, for its
/// tickets and its pull requests alike, so that both keep to one count of what
/// GitHub lets be asked.
struct GitHub: Sendable {
    let client: GitHubClient
    let desk: PullRequestDesk
    let tickets: TicketDesk

    private static let kept = OSAllocatedUnfairLock<GitHub?>(initialState: nil)

    /// Made when it is first needed. The tokens are as they are at each request.
    static func shared(_ app: PluginServer.App) -> GitHub {
        kept.withLock { kept in
            if let kept { return kept }
            let client = GitHubClient(
                token: { app.token(for: "github") },
                // The app renews it when it is asked, which it only is by those who need one.
                renewed: {
                    await app.renewAccounts()
                    return app.token(for: "github")
                },
                fallback: { app.fallbackToken(for: "github") }, budget: GitHubBudget(),
                onRefused: { if let refusal = try? JSON(encoding: $0) { app.refused("github", refusal) } })
            let made = GitHub(
                client: client, desk: PullRequestDesk(client: client) { app.send($0) },
                tickets: TicketDesk(reader: { GitHubIssues(client: client, memory: GitHubIssues.memory) }) { app.send($0) })
            kept = made
            return made
        }
    }

    static var handlers: [String: PluginServer.Handler] {
        var handlers = GitHubIssues.handlers
        handlers["pulls/refresh"] = { params, call in
            try await shared(call.app).desk.check(agent: params["agent"]?.text ?? "")
            return [:]
        }
        return handlers
    }
}
