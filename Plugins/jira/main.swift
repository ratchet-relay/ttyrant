import PluginKit

// Jira Cloud as a source of tickets.
PluginServer(
    id: "jira", handlers: JiraTickets.handlers,
    onContext: { await Jira.desk($1).take($0) },
    onSettings: { await Jira.settingsChanged($0) }
).run()
