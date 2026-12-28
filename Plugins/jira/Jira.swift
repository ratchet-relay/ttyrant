import Foundation
import os
import PluginKit

/// What the plugin has for as long as it runs.
enum Jira {
    private struct Kept {
        var desk: TicketDesk
        /// Whose tickets it reads.
        var signIn: JiraSignIn?
    }
    private static let kept = OSAllocatedUnfairLock<Kept?>(initialState: nil)

    /// Of all that the plugin asks Jira.
    static let counter = RequestCounter()

    /// With the sign-in as it is now.
    static func tickets(_ app: PluginServer.App) -> JiraTickets { JiraTickets(client: .shared, signIn: JiraSignIn(app.settings)) }

    /// Decides when tickets are read again. Made when it is first needed.
    static func desk(_ app: PluginServer.App) -> TicketDesk {
        kept.withLock { kept in
            if let kept { return kept.desk }
            let settings = app.settings
            counter.set(limit: limit(settings))
            counter.report { app.send($0) }
            let made = TicketDesk(pace: pace(settings), counter: counter, reader: { tickets(app) }) { app.send($0) }
            kept = Kept(desk: made, signIn: JiraSignIn(settings))
            return made
        }
    }

    static func settingsChanged(_ app: PluginServer.App) async {
        let desk = desk(app), settings = app.settings, signIn = JiraSignIn(settings)
        counter.set(limit: limit(settings))
        await desk.set(pace(settings))
        let isAnother = kept.withLock { kept in
            defer { kept?.signIn = signIn }
            return kept?.signIn != signIn
        }
        // Reads all that is on screen again, which no other setting is a reason for.
        if isAnother { await desk.signInChanged() }
    }

    /// By the ids in the manifest, which has the defaults and the ranges too.
    static func pace(_ settings: JSON) -> TicketDesk.Pace {
        var pace = TicketDesk.Pace()
        pace.isAutomatic = settings["automatic"] != false
        pace.followsAgents = settings["followAgents"] != false
        if let minutes = settings["ticketMinutes"]?.integer { pace.shown = max(Double(minutes) * 60, 10) }
        return pace
    }

    /// Whether the user wants only what they ask for, or has reached their limit.
    static func asksNothingUnasked(_ settings: JSON, _ counter: RequestCounter = counter) -> Bool {
        !pace(settings).isAutomatic || counter.pause != nil
    }

    /// The most requests in an hour; nil for no limit.
    static func limit(_ settings: JSON) -> Int? { settings["hourlyLimit"]?.integer }
}
