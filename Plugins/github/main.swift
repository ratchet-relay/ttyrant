import PluginKit

// GitHub's issues as tickets, and its pull requests.
PluginServer(
    id: "github", handlers: GitHub.handlers,
    onEvent: { await GitHub.shared($1).desk.take($0) },
    onContext: {
        // First, as the other may have to wait for git.
        await GitHub.shared($1).tickets.take($0)
        await GitHub.shared($1).desk.take($0)
    },
    onSettings: { await GitHub.shared($0).set(GitHubSettings($0.settings)) },
    onAccounts: { await GitHub.shared($0).accountsChanged() }
).run()
