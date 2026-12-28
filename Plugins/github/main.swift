import PluginKit

// GitHub's issues as tickets, its pull requests, and the sign-in they are asked for with.
PluginServer(
    id: "github", handlers: GitHub.handlers,
    onEvent: { await GitHub.shared($1).desk.take($0) },
    onContext: {
        // First, as the other may have to wait for git.
        await GitHub.shared($1).tickets.take($0)
        await GitHub.shared($1).desk.take($0)
    },
    onSettings: { await GitHub.shared($0).set(GitHubSettings($0.settings)) },
    // A renewal under way is finished and saved, and a `gh` that runs is waited for.
    onStop: { _ in await GitHub.existing?.access.finish() }
).run()
