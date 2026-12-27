import PluginKit

// Jira Cloud as a source of tickets.
PluginServer(
    id: "jira", handlers: JiraTickets.handlers,
    onContext: { await Jira.desk($1).take($0) },
    // Its sign-in is all that it has.
    onSettings: { await Jira.desk($0).signInChanged() }
).run()
