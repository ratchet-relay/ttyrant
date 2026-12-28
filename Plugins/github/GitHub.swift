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
    let access: GitHubAccess

    private static let kept = OSAllocatedUnfairLock<GitHub?>(initialState: nil)

    /// Nil until something has needed it.
    static var existing: GitHub? { kept.withLock { $0 } }

    /// Made when it is first needed. The tokens are as they are at each request.
    static func shared(_ app: PluginServer.App) -> GitHub {
        kept.withLock { kept in
            if let kept { return kept }
            let settings = GitHubSettings(app.settings)
            let counter = RequestCounter()
            counter.set(limit: settings.limit)
            counter.report { app.send($0) }
            let account = GitHubAccount(
                vault: AppVault(app: app), file: GitHubUserFile(folder: app.dataFolder),
                count: { counter.count($0.rawValue, account: RequestLog.names[$1 ? 1 : 0]) },
                // From the start, so that no change goes untold. There is nobody to tell before this is kept.
                onChange: { Task { await existing?.signInChanged() } },
                // Only opened while the user's press of the button is being handled: the app sees to that.
                open: { page in (try? await app.open(page: page.absoluteString)) ?? false })
            let access = GitHubAccess(account: account, fallsBack: settings.fallsBackToCLI)
            let client = GitHubClient(
                token: { await access.token() }, renewed: { await access.tokenAfterRefusal() },
                fallback: { await access.fallback() }, budget: GitHubBudget(),
                onRefused: { refusal in Task { await access.note(refusal) } }, log: RequestLog(counter: counter))
            let made = GitHub(
                client: client, desk: PullRequestDesk(client: client, rules: settings.pulls, counter: counter, lack: { access.lack }) { app.send($0) },
                tickets: TicketDesk(
                    pace: settings.tickets, counter: counter, reader: { GitHubIssues(client: client, memory: GitHubIssues.memory, lack: { access.lack }) }
                ) { app.send($0) }, counter: counter, access: access)
            kept = made
            return made
        }
    }

    /// The user has changed a setting, or the app has read a sign-in it could not before.
    func set(_ settings: GitHubSettings) async {
        counter.set(limit: settings.limit)
        await desk.set(settings.pulls)
        await tickets.set(settings.tickets)
        // A sign-in that the app could not read before and has now tells of the change itself.
        if await access.set(fallsBack: settings.fallsBackToCLI) { await signInChanged() }
        _ = try? await access.account.known()
    }

    /// The user signed in or out, there is another token, or another sign-in may be used now.
    func signInChanged() async {
        // Another user's points are not these.
        for name in RequestLog.names { counter.note(nil, of: name) }
        await access.signInChanged()
        await desk.accountsChanged()
        await tickets.signInChanged()
    }

    static var handlers: [String: PluginServer.Handler] {
        var handlers = GitHubIssues.handlers
        handlers["pulls/refresh"] = { params, call in
            try await shared(call.app).desk.check(agent: params["agent"]?.text ?? "")
            return [:]
        }
        handlers["settings/status"] = { _, call in await shared(call.app).access.status() }
        // The one button is that of the account: a sign-in in the browser. Canceling the
        // call cancels the wait for the browser's answer.
        handlers["settings/press"] = { params, call in
            guard params["button"]?.text == GitHubAccess.button else {
                throw PluginServer.Refusal(code: PluginMessage.invalidParamsCode, "GitHub has no such button.")
            }
            do {
                try await shared(call.app).access.account.signIn()
            } catch let error as AccountError {
                if error == .canceled, Task.isCancelled { throw CancellationError() }
                throw PluginServer.Refusal(error.localizedDescription)
            }
            return .null
        }
        handlers["settings/signOut"] = { _, call in
            do {
                try await shared(call.app).access.account.signOut()
            } catch let error as AccountError {
                throw PluginServer.Refusal(error.localizedDescription)
            }
            return .null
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
