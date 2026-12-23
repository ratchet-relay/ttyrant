import Foundation

/// What a session did in a day that only the hooks tell.
public struct SessionTime: Codable, Equatable, Sendable {
    /// Seconds Claude was at work.
    public var working: Double = 0
    /// Seconds a turn was held up by a request or a question for the user.
    public var blocked: Double = 0
    /// Seconds from the end of a turn to the next prompt. Time in which work
    /// left in the background still ran is not here.
    public var done: Double = 0
    public var turns = 0
    /// The times Claude asked to use a tool.
    public var approvals = 0
    public var compactions = 0

    public init() {}

    /// What an event adds to the counts; nil when nothing.
    public init?(counting event: AgentEvent) {
        switch event.name {
        case "UserPromptSubmit": turns = 1
        case "PermissionRequest" where event.toolName != Agent.questionTool && event.toolName != Agent.planTool:
            approvals = 1
        case "SessionStart" where event.reason == "compact": compactions = 1
        default: return nil
        }
    }

    public static func += (a: inout SessionTime, b: SessionTime) {
        a.working += b.working
        a.blocked += b.blocked
        a.done += b.done
        a.turns += b.turns
        a.approvals += b.approvals
        a.compactions += b.compactions
    }
}

/// Times how long each pane's session is at work and waits on the user.
public struct SessionClock: Sendable {
    /// A stretch of a session's time spent one way.
    public struct Span: Equatable, Sendable {
        public var session: String
        public var directory: String?
        public var kind: Kind
        public var ended: Date
        public var seconds: Double
    }

    public enum Kind: Sendable {
        case working, blocked, done
    }

    private struct Running {
        var session: String
        var directory: String?
        var kind: Kind
        var since: TimeInterval
    }

    /// By pane.
    private var running: [String: Running] = [:]

    public init() {}

    /// The spans that have ended, as the agents now stand. `settling` ends
    /// every span and starts it over, so what has passed can be saved.
    ///
    /// Spans are measured by `uptime`, which stops while the Mac sleeps.
    public mutating func read(
        _ agents: [Agent], settling: Bool = false, at date: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [Span] {
        var now: [String: Running] = [:]
        for agent in agents {
            guard let session = agent.sessionID, let kind = Self.kind(of: agent) else { continue }
            now[agent.paneID] = Running(session: session, directory: agent.directory, kind: kind, since: uptime)
        }
        var spans: [Span] = []
        for (pane, was) in running {
            if !settling, let next = now[pane], next.session == was.session, next.kind == was.kind {
                now[pane] = was
            } else if uptime > was.since {
                spans.append(
                    Span(
                        session: was.session, directory: was.directory, kind: was.kind, ended: date,
                        seconds: uptime - was.since))
            }
        }
        running = now
        return spans
    }

    private static func kind(of agent: Agent) -> Kind? {
        switch agent.state {
        case .working: .working
        case .blocked: .blocked
        case .done: agent.isWaitingOnTasks ? nil : .done
        // A compaction leaves the agent idle in the middle of its turn.
        case .idle: agent.turns.last?.isRunning == true ? .working : nil
        }
    }
}
