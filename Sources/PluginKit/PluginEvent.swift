import Foundation

/// Something that happened in the app. It goes to the plugins whose manifest
/// lists its name in `events`, and says nothing of any platform: what it means
/// there, and what to do about it, is the plugin's to know.
///
/// It has no answer, and one that could not be sent is not sent later. How
/// things stand is in the `PluginContext`.
public struct PluginEvent: Codable, Equatable, Sendable {
    public enum Name: String, CaseIterable, Codable, Sendable {
        /// A session began, or came back: `reason` says how.
        case sessionStarted = "session.started"
        case sessionEnded = "session.ended"
        /// The user asked something: `text`.
        case promptSent = "prompt.sent"
        /// A shell command an agent ran is over: `command`, `output`, `errors` and `outcome`.
        /// One that ran in the background is told of when it ends, with the last of what it printed.
        case commandFinished = "command.finished"
        /// `outcome` says how.
        case turnEnded = "turn.ended"
        /// An agent that worked waits for the user now.
        case agentIdle = "agent.idle"
        /// An agent works in another folder, or its folder has another branch: `folder`.
        case branchChanged = "branch.changed"
        /// The app came to the front.
        case appActivated = "app.activated"
        case appDeactivated = "app.deactivated"
        /// The Mac has slept.
        case systemWoke = "system.woke"
    }

    public enum Outcome: String, Codable, Sendable {
        case finished, failed, interrupted
    }

    /// Unlike any other's. An update can name it as its cause.
    public var id: String
    public var name: Name
    /// When it happened, in seconds since 1970.
    public var time: Double
    /// Which agent it is about, as the context names it.
    public var agent: String?
    public var session: String?
    /// The turn it belongs to, by the id of the prompt that began it.
    public var turn: String?
    /// Where a command ran, or the folder of `branch`.
    public var folder: String?
    /// `startup`, `resume`, `clear` or `compact` for a session that started,
    /// or why it ended; others may come.
    public var reason: String?
    public var text: String?
    public var command: String?
    /// What the command printed. The agent may have its errors in here too.
    public var output: String?
    /// What is known to be its errors.
    public var errors: String?
    public var outcome: Outcome?
    /// When a command that is over began, in seconds since 1970. Nil when that is not known.
    public var began: Double?
    public var branch: String?

    public init(_ name: Name, agent: String? = nil, session: String? = nil, turn: String? = nil, at date: Date = Date()) {
        id = UUID().uuidString.lowercased()
        self.name = name
        time = date.timeIntervalSince1970
        self.agent = agent
        self.session = session
        self.turn = turn
    }
}

/// How things stand in the app, for the plugins that are sent events or have
/// pull requests or tickets: one
/// that starts late, or again, has missed some. Always whole.
public struct PluginContext: Codable, Equatable, Sendable {
    public struct Folder: Codable, Equatable, Sendable {
        public var path: String
        /// Nil when none is checked out, or it is not known yet.
        public var branch: String?
        /// Whether that is the branch the others start from.
        public var isDefaultBranch: Bool
        /// Whether it is a linked worktree, not the repository's main one.
        public var isWorktree: Bool

        public init(path: String, branch: String? = nil, isDefaultBranch: Bool = false, isWorktree: Bool = false) {
            self.path = path
            self.branch = branch
            self.isDefaultBranch = isDefaultBranch
            self.isWorktree = isWorktree
        }
    }

    public struct Agent: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable {
            /// Nothing was asked of it yet.
            case idle
            case working
            /// Asking for a permission.
            case blocked
            /// Its turn is over.
            case done
        }

        public var id: String
        public var session: String?
        public var state: State
        /// The working trees its session works in, the present one first.
        public var folders: [Folder]
        /// The URLs of the pull requests of its sessions, and which of them it
        /// waits for news of. Only for a plugin that provides `pulls`, and of
        /// every platform's: another's are not its to look up.
        public var pulls: [String]?
        public var awaitedPulls: [String]?
        /// The plugin's own ids of the tickets listed for it, without those
        /// done long ago. Only for a plugin that provides `tickets`.
        public var tickets: [String]?

        public init(
            id: String, session: String? = nil, state: State, folders: [Folder] = [], pulls: [String]? = nil,
            awaitedPulls: [String]? = nil, tickets: [String]? = nil
        ) {
            self.id = id
            self.session = session
            self.state = state
            self.folders = folders
            self.pulls = pulls
            self.awaitedPulls = awaitedPulls
            self.tickets = tickets
        }
    }

    /// Whether the app is in front.
    public var isInFront: Bool
    public var agents: [Agent]
    /// The plugin's own ids of the tickets in the lists on screen, and of
    /// those open to be read. Only for a plugin that provides `tickets`.
    public var shownTickets: [String]?
    public var openTickets: [String]?

    public init(
        isInFront: Bool = false, agents: [Agent] = [], shownTickets: [String]? = nil, openTickets: [String]? = nil
    ) {
        self.isInFront = isInFront
        self.agents = agents
        self.shownTickets = shownTickets
        self.openTickets = openTickets
    }

    /// Without what only a plugin that provides `pulls` is told.
    public var withoutPulls: PluginContext {
        var context = self
        for index in agents.indices { (context.agents[index].pulls, context.agents[index].awaitedPulls) = (nil, nil) }
        return context
    }

    /// Without what only a plugin that provides `tickets` is told.
    public var withoutTickets: PluginContext {
        var context = self
        (context.shownTickets, context.openTickets) = (nil, nil)
        for index in agents.indices { context.agents[index].tickets = nil }
        return context
    }

    /// Without the sessions and where they work, which a plugin that only has tickets is not told.
    public var withoutWork: PluginContext {
        var context = self
        for index in agents.indices { (context.agents[index].session, context.agents[index].folders) = (nil, []) }
        return context
    }
}

/// News a plugin has for the app without being asked.
public struct PluginUpdate: Equatable, Sendable {
    /// What it is news of: a role from the plugin's manifest.
    public var role: String
    /// The id of the event that led to it, if one did.
    public var cause: String?
    public var content: JSON

    public init(role: String, cause: String? = nil, content: JSON) {
        self.role = role
        self.cause = cause
        self.content = content
    }

    /// Nil when it is not one.
    public init?(_ params: JSON?) {
        guard let role = params?["role"]?.text, let content = params?["content"] else { return nil }
        self.init(role: role, cause: params?["cause"]?.text, content: content)
    }

    public var params: JSON {
        var fields: [String: JSON] = ["role": .string(role), "content": content]
        fields["cause"] = cause.map(JSON.string)
        return .object(fields)
    }
}
