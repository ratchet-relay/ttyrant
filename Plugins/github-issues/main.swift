import PluginKit

// GitHub Issues as a source of tickets.
PluginServer(id: "github-issues", version: "1.0.0", handlers: GitHubIssues.handlers).run()
