import Foundation
import PluginKit

/// What the user has set, by the ids in the manifest, which has the defaults and the ranges too.
struct GitHubSettings: Equatable, Sendable {
    var pulls = PullRequestDesk.Rules()
    var tickets = TicketDesk.Pace()
    /// The most requests in an hour; nil for no limit.
    var limit: Int?
    /// Whether the GitHub CLI's sign-in may stand in for the plugin's own where that cannot be used.
    var fallsBackToCLI = true

    init(_ settings: JSON) {
        func isOn(_ id: String) -> Bool { settings[id] != false }
        func time(_ id: String, _ unit: TimeInterval, _ take: (TimeInterval) -> Void) {
            if let number = settings[id]?.integer { take(max(Double(number) * unit, 10)) }
        }
        pulls.pace.isAutomatic = isOn("automatic")
        pulls.followsAgents = isOn("followAgents")
        pulls.findsByBranch = isOn("findByBranch")
        time("runningSeconds", 1) { pulls.pace.active = $0 }
        time("openSeconds", 1) { pulls.pace.settled = $0 }
        time("backgroundMinutes", 60) { pulls.pace.background = $0 }
        tickets.isAutomatic = pulls.pace.isAutomatic
        tickets.followsAgents = pulls.followsAgents
        time("ticketMinutes", 60) { tickets.shown = $0 }
        limit = settings["hourlyLimit"]?.integer
        fallsBackToCLI = isOn("cliFallback")
    }
}
