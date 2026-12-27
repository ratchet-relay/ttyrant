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
    onAccounts: {
        await GitHub.shared($0).desk.accountsChanged()
        await GitHub.shared($0).tickets.signInChanged()
    }
).run()
