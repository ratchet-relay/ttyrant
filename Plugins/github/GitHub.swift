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
    let counter: RequestCounter

    private static let kept = OSAllocatedUnfairLock<GitHub?>(initialState: nil)

    /// Made when it is first needed. The tokens are as they are at each request.
    static func shared(_ app: PluginServer.App) -> GitHub {
        kept.withLock { kept in
            if let kept { return kept }
            let settings = GitHubSettings(app.settings)
            let counter = RequestCounter()
            counter.set(limit: settings.limit)
            counter.report { app.send($0) }
            let client = GitHubClient(
                token: { app.token(for: "github") },
                // The app renews it when it is asked, which it only is by those who need one.
                renewed: {
                    await app.renewAccounts()
                    return app.token(for: "github")
                },
                fallback: { app.fallbackToken(for: "github") }, budget: GitHubBudget(),
                onRefused: { if let refusal = try? JSON(encoding: $0) { app.refused("github", refusal) } },
                log: RequestLog(counter: counter))
            let made = GitHub(
                client: client, desk: PullRequestDesk(client: client, rules: settings.pulls, counter: counter) { app.send($0) },
                tickets: TicketDesk(
                    pace: settings.tickets, counter: counter, reader: { GitHubIssues(client: client, memory: GitHubIssues.memory) }
                ) { app.send($0) }, counter: counter)
            kept = made
            return made
        }
    }

    func set(_ settings: GitHubSettings) async {
        counter.set(limit: settings.limit)
        await desk.set(settings.pulls)
        await tickets.set(settings.tickets)
    }

    func accountsChanged() async {
        // Another user's points are not these.
        for name in RequestLog.names { counter.note(nil, of: name) }
        await desk.accountsChanged()
        await tickets.signInChanged()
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

/// Has what the client sends counted, each sign-in's apart, as GitHub does.
struct RequestLog: GitHubRequestLog {
    static let names = ["TTYrant’s sign-in", "GitHub CLI’s sign-in"]

    let counter: RequestCounter

    private static func name(isOther: Bool) -> String { names[isOther ? 1 : 0] }

    func sent(for purpose: String, isOther: Bool) { counter.count(purpose, account: Self.name(isOther: isOther)) }

    func left(_ quota: GitHubBudget.Quota, isOther: Bool) {
        counter.note(
            .init(limit: quota.limit, remaining: quota.remaining, resets: quota.reset, unit: "points"),
            of: Self.name(isOther: isOther))
    }
}
