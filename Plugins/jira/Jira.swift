import os
import PluginKit

/// What the plugin has for as long as it runs.
enum Jira {
    private static let kept = OSAllocatedUnfairLock<TicketDesk?>(initialState: nil)

    /// With the sign-in as it is now.
    static func tickets(_ app: PluginServer.App) -> JiraTickets { JiraTickets(client: .shared, signIn: JiraSignIn(app.settings)) }

    /// Decides when tickets are read again. Made when it is first needed.
    static func desk(_ app: PluginServer.App) -> TicketDesk {
        kept.withLock { kept in
            if let kept { return kept }
            let made = TicketDesk(reader: { tickets(app) }) { app.send($0) }
            kept = made
            return made
        }
    }
}
