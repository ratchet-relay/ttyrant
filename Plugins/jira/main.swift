import PluginKit

// Jira Cloud as a source of tickets.
PluginServer(id: "jira", version: "1.0.0", handlers: JiraTickets.handlers).run()
