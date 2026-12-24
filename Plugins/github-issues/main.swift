import PluginKit

// GitHub Issues as a source of tickets. So far it only says what it is; what
// it can be asked comes with issue 328.
PluginServer(id: "github-issues", version: "1.0.0", handlers: [:]).run()
