import Foundation
import PluginKit
import TTYrantKit

/// What git last said of each working tree. They are read at different times
/// and from different places, and one that was begun earlier may end later.
struct FolderReadings {
    private var latest: [String: (folder: PluginContext.Folder, date: Date)] = [:]

    subscript(path: String) -> PluginContext.Folder? { latest[path]?.folder }

    /// `date` is when git was asked.
    mutating func note(_ folder: PluginContext.Folder, at date: Date) {
        if let known = latest[folder.path], known.date > date { return }
        latest[folder.path] = (folder, date)
    }

    mutating func keep(only paths: Set<String>) { latest = latest.filter { paths.contains($0.key) } }
}

/// The tickets the plugins may want to keep up with, of all of them. Each is told of its own.
struct PluginTickets: Equatable {
    /// Those listed for each agent, by its pane, without those done long ago.
    var listed: [String: [AgentTicket.ID]] = [:]
    /// Those in the lists on screen.
    var shown: Set<AgentTicket.ID> = []
    /// Those whose page is on screen.
    var open: Set<AgentTicket.ID> = []

    /// The context with what is a plugin's of these.
    func added(to context: PluginContext, for plugin: String) -> PluginContext {
        func own(_ ids: some Sequence<AgentTicket.ID>) -> [String] { ids.filter { $0.plugin == plugin }.map(\.ticket) }
        var context = context
        // In an order, so that the same is not taken for a change.
        (context.shownTickets, context.openTickets) = (own(shown).sorted(), own(open).sorted())
        for index in context.agents.indices { context.agents[index].tickets = own(listed[context.agents[index].id] ?? []) }
        return context
    }
}

/// Tells the plugins what happens in the app, in words that are of no
/// platform. Which of them hears of what is for `PluginStore` to know.
@MainActor
final class PluginFeed {
    var onEvent: (PluginEvent) -> Void = { _ in }
    var onContext: (PluginContext, PluginTickets) -> Void = { _, _ in }

    private(set) var context = PluginContext()
    private(set) var tickets = PluginTickets()

    /// One of Claude's hooks has reported.
    func took(_ event: AgentEvent, at date: Date) {
        if let told = Self.event(event, at: date) { onEvent(told) }
    }

    /// The agents, where they work, or their tickets may have changed.
    func update(agents: [PluginContext.Agent], tickets: PluginTickets = PluginTickets(), at date: Date = Date()) {
        guard agents != context.agents || tickets != self.tickets else { return }
        let before = Dictionary(context.agents.map { ($0.id, $0) }) { $1 }
        context.agents = agents
        self.tickets = tickets
        onContext(context, tickets)
        for agent in agents {
            for event in Self.events(of: agent, after: before[agent.id], at: date) { onEvent(event) }
        }
    }

    func isInFront(_ isInFront: Bool) {
        guard isInFront != context.isInFront else { return }
        context.isInFront = isInFront
        onContext(context, tickets)
        onEvent(PluginEvent(isInFront ? .appActivated : .appDeactivated))
    }

    func wokeUp() { onEvent(PluginEvent(.systemWoke)) }

    /// Nil for what is not told, such as a tool that is no command.
    static func event(_ event: AgentEvent, at date: Date) -> PluginEvent? {
        func told(_ name: PluginEvent.Name) -> PluginEvent {
            PluginEvent(name, agent: event.paneID, session: event.sessionID, turn: event.promptID, at: date)
        }
        switch event.name {
        case "SessionStart", "SessionEnd":
            var told = told(event.name == "SessionStart" ? .sessionStarted : .sessionEnded)
            told.folder = event.directory
            told.reason = event.reason
            return told
        case "UserPromptSubmit":
            guard let text = event.askedByUser else { return nil }
            var told = told(.promptSent)
            told.folder = event.directory
            told.text = text
            return told
        case "Stop", "StopFailure", "Interrupt":
            // A subagent stopping is not the turn ending.
            guard event.subagentID == nil else { return nil }
            var told = told(.turnEnded)
            told.outcome = event.name == "Stop" ? .finished : event.name == "Interrupt" ? .interrupted : .failed
            return told
        case "PostToolUse", "PostToolUseFailure":
            guard let command = event.command else { return nil }
            var told = told(.commandFinished)
            told.folder = event.directory
            told.command = command
            told.output = event.output
            told.errors = event.errors
            told.outcome = event.name == "PostToolUse" ? .finished : .failed
            told.began = event.duration.map { date.timeIntervalSince1970 - $0 }
            return told
        default: return nil
        }
    }

    /// What the context tells of an agent that no hook does.
    private static func events(
        of agent: PluginContext.Agent, after before: PluginContext.Agent?, at date: Date
    ) -> [PluginEvent] {
        var events: [PluginEvent] = []
        let waits = agent.state == .idle || agent.state == .done
        if waits, before?.state == .working || before?.state == .blocked {
            events.append(PluginEvent(.agentIdle, agent: agent.id, session: agent.session, at: date))
        }
        for folder in agent.folders {
            guard let branch = folder.branch,
                before?.folders.first(where: { $0.path == folder.path })?.branch != branch
            else { continue }
            var event = PluginEvent(.branchChanged, agent: agent.id, session: agent.session, at: date)
            event.folder = folder.path
            event.branch = branch
            events.append(event)
        }
        return events
    }
}
