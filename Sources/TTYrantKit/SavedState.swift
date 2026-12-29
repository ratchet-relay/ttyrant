import Foundation

/// What the app writes down to open the same way next time: each window's
/// place on screen and layout, and for each pane the directory it was in
/// and the Claude session running there. Written while the app runs, when
/// any of it has changed, and once more when it quits.
public struct SavedState: Equatable, Codable, Sendable {
    public struct Frame: Equatable, Codable, Sendable {
        public var x, y, width, height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public struct Pane: Equatable, Codable, Sendable {
        public var id: PaneID
        public var directory: String?
        /// The id of the Claude session that was running in the pane.
        public var claudeSession: String?
        /// Where Claude keeps that session's conversation.
        public var claudeTranscript: String?
        /// The folder to resume that session from, when the pane's shell is in
        /// another one. Nil when it is `directory`.
        public var claudeDirectory: String?
        /// The kind of pane, nil for a terminal: files written before there
        /// were other kinds say nothing, and a terminal still writes nothing.
        public var kind: String?
        /// What a pane of another kind needs to come back as it was, in its
        /// own terms: a query tab keeps its driver, its connection without
        /// the password, and its text. Nil for a terminal.
        public var settings: [String: String]?
        /// The ticket open for the pane's agent, as it was
        /// last read. Nil when there was none, and in files saved before it
        /// was kept here.
        public var ticket: AgentTicket?
        /// The session of the agent that ticket was open over. It comes back
        /// only over that session, and not over another that is in the pane.
        public var ticketSession: String?

        public init(
            id: PaneID, directory: String?, claudeSession: ClaudeSession? = nil, kind: String? = nil,
            settings: [String: String]? = nil, ticket: AgentTicket? = nil, ticketSession: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.settings = settings
            self.ticket = ticket
            self.ticketSession = ticket == nil ? nil : ticketSession
            self.directory = claudeSession?.directory ?? directory
            self.claudeSession = claudeSession?.id
            claudeTranscript = claudeSession?.transcript
        }

        /// Notes where the pane's shell is while its session is not back.
        public mutating func shellMoved(to folder: String) {
            let resumesFrom = claudeDirectory ?? directory
            directory = folder
            claudeDirectory = resumesFrom == folder ? nil : resumesFrom
        }

        /// What our `claude` stand-in is told about the session, for the pane's shell.
        public var resumeEnvironment: [String: String] {
            guard let claudeSession else { return [:] }
            var environment = ["TTYRANT_SAVED_SESSION": claudeSession]
            environment["TTYRANT_SAVED_DIRECTORY"] = claudeDirectory
            return environment
        }

        /// What to type at the pane's prompt to get Claude back, or nil when
        /// it was not running there. Our `claude` stand-in finds out what has
        /// become of the session: it may run in the background, have gone on
        /// there under another id, or have no conversation to resume. Not
        /// resumed when the id is not the UUID it should be, as it ends up on
        /// a command line.
        public var resumeCommand: String? {
            guard let claudeSession else { return nil }
            return UUID(uuidString: claudeSession) == nil ? "claude" : "claude --resume \(claudeSession)"
        }
    }

    public struct Window: Equatable, Codable, Sendable {
        public var frame: Frame
        /// Workspaces, tabs, splits, what is selected, and the docks with their widths.
        public var layout: WindowLayout
        public var panes: [Pane]

        public init(frame: Frame, layout: WindowLayout, panes: [Pane]) {
            self.frame = frame
            self.layout = layout
            self.panes = panes
        }

        public func pane(_ id: PaneID) -> Pane? { panes.first { $0.id == id } }
    }

    /// Back to front, so the last one ends up on top.
    public var windows: [Window]
    /// The docks of the window used last, for a window opened when no
    /// window is open.
    public var docks: [DockEdge: Dock]?
    /// The left dock of the window used last, as builds before panels could
    /// move wrote it. Read when `docks` is missing; no longer written.
    public var leftDock: Dock?
    /// False in a state written while the app ran: found at launch, it
    /// means the app never got to quit. Nil in a state from a build that
    /// wrote only at quit.
    public var endedCleanly: Bool?

    public init(windows: [Window] = [], docks: [DockEdge: Dock]? = nil, endedCleanly: Bool? = true) {
        self.windows = windows
        self.docks = docks
        self.endedCleanly = endedCleanly
    }

    /// The docks to open a window with when none is open: the ones written
    /// last, or a left dock from an older file.
    public var lastDocks: [DockEdge: Dock]? { docks ?? leftDock.map { [.left: $0] } }

    /// True when the app that wrote this went down without quitting.
    public var isFromACrash: Bool { endedCleanly == false }

    public static let standardURL = ShellIntegration.standard.root.appendingPathComponent("state.json")

    /// The state in a file, or nil when there is none or it cannot be read:
    /// a state from a build that wrote it differently is not worth an error.
    /// A file at an older version is saved at the current one, its original
    /// kept beside it.
    public static func load(from url: URL = standardURL) -> SavedState? {
        let read = (try? FileFormat.state.upgradeInPlace(at: url)) ?? FileFormat.state.read(try? Data(contentsOf: url))
        guard let body = read.body else { return nil }
        return try? JSONDecoder().decode(SavedState.self, from: body)
    }

    /// Thrown in place of saving over a state this build must not replace,
    /// such as one a newer build wrote.
    public struct NotSavedOver: Error, CustomStringConvertible {
        public let status: FileFormat.Status
        public var description: String { "the saved windows file is not one this build may replace (\(status))" }
    }

    public func save(to url: URL = Self.standardURL) throws {
        try PrivateFiles.createFolder(at: url.deletingLastPathComponent())
        let existing = FileFormat.state.read(try? Data(contentsOf: url))
        guard existing.status.allowsWriting else { throw NotSavedOver(status: existing.status) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFiles.write(FileFormat.state.stamped(encoder.encode(self)), to: url)
    }
}

/// A Claude session running in a pane, as Claude's `SessionStart` hook
/// reported it.
public struct ClaudeSession: Equatable, Sendable {
    public var id: String
    /// The directory Claude was started in; a session is resumed from there.
    public var directory: String?
    public var transcript: String?

    public init(id: String, directory: String?, transcript: String?) {
        self.id = id
        self.directory = directory
        self.transcript = transcript
    }

    /// Reads the hook's JSON. Nil unless it names a session.
    public init?(hookPayload data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = object["session_id"] as? String, !id.isEmpty
        else { return nil }
        self.id = id
        directory = object["cwd"] as? String
        transcript = object["transcript_path"] as? String
    }
}
