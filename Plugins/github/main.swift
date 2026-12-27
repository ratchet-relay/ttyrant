import PluginKit

// GitHub's issues as tickets, and its pull requests.
PluginServer(
    id: "github", handlers: GitHub.handlers,
    onEvent: { await GitHub.shared($1).desk.take($0) },
    onContext: { await GitHub.shared($1).desk.take($0) },
    onAccounts: { await GitHub.shared($0).desk.accountsChanged() }
).run()
