import Foundation
import PluginHost
import PluginKit
import Observation
import TTYrantKit

/// Where the working tree an agent works in stands in git.
struct AgentGit: Equatable, Sendable {
    var branch: String
    /// The working tree's folder, when it is a linked one and not the main.
    var worktree: String?
    var files: Int
    var added: Int
    var deleted: Int
    /// The branch checked out, when one is: what a pull request is looked up by.
    var branchName: String?
    var root: String
    /// What the branch has committed beyond the remote's default branch.
    var progress: BranchProgress?
    var pull: PullRequest?
    /// What keeps `pull` from being kept current, where the user can do
    /// something about it: no sign-in, or an organization's refusal.
    var pullTrouble: PullRequestReport.Trouble?
    /// Whether the branch is the one the others start from.
    var isDefaultBranch = false

    init(_ status: GitStatus) {
        branch = status.headName
        branchName = status.branch
        root = status.root
        if let main = status.worktrees.first?.path, main != status.root {
            worktree = (status.root as NSString).lastPathComponent
        }
        files = status.files.count
        let lines = status.files.flatMap { [$0.stagedLines, $0.unstagedLines] }.compactMap { $0 }
        added = lines.reduce(0) { $0 + ($1.added ?? 0) }
        deleted = lines.reduce(0) { $0 + ($1.deleted ?? 0) }
    }
}

/// Somebody, such as an organization, who keeps an agent's pull requests from
/// being looked up, and which.
struct PullRequestRefusal: Equatable, Sendable {
    /// One of them, by its URL, as far as its plugin says what it is.
    struct Missed: Equatable, Sendable {
        var url: String
        var owner: String?
        var repository: String?
    }
    var trouble: PullRequestReport.Trouble
    /// None when it is not known whether there are any: only that a branch was pushed.
    var missed: [Missed] = []

    var message: String { "Can’t check \(names). \(trouble.message)" }

    private var names: String {
        guard let first = missed.first else {
            return "\(trouble.owner.map { "\($0) for " } ?? "")this session’s pull requests"
        }
        let numbers = missed.compactMap { PullRequest.number(of: $0.url) }.sorted().map(String.init)
        let place = missed.allSatisfy { $0.repository == first.repository } ? first.repository : trouble.owner ?? first.owner
        return (numbers.count == 1 ? "PR " : "PRs ") + numbers.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
            + (place.map { " in \($0)" } ?? "")
    }

    /// Adds one, to those of the same refusal if there are any.
    static func note(_ trouble: PullRequestReport.Trouble, of missed: [Missed], in all: inout [PullRequestRefusal]) {
        guard let index = all.firstIndex(where: { $0.trouble == trouble }) else {
            all.append(PullRequestRefusal(trouble: trouble, missed: missed))
            return
        }
        for one in missed where !all[index].missed.contains(one) { all[index].missed.append(one) }
    }
}

/// The app's agents: every pane's Claude session, in every window, as the
/// hooks report it.
@MainActor
@Observable
final class AgentStore {
    private(set) var roster = AgentRoster()
    /// Where the models' context windows are kept between runs.
    @ObservationIgnored private let defaults: UserDefaults?
    private static let windowsKey = "agentContextWindows"

    /// Where each session's turns are saved; none in tests unless given.
    @ObservationIgnored private let archive: URL?
    /// The sessions whose saved turns each pane has been given.
    @ObservationIgnored private var restored: [String: Set<String>] = [:]
    /// The panes whose turns changed since they were last saved.
    @ObservationIgnored private var unsaved: Set<String> = []
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var sweeping: Task<Void, Never>?
    /// Where token usage and session time are kept by day; none in tests
    /// unless given.
    @ObservationIgnored private let usage: UsageRecorder?
    @ObservationIgnored private var clock = SessionClock()
    @ObservationIgnored private var indexing: Task<Void, Never>?
    /// The turns the user removed this run. By session and start, not by
    /// number: a new Claude in the pane numbers its turns from one again.
    private(set) var removedTurns: Set<RemovedTurn> = []
    struct RemovedTurn: Hashable {
        var pane: String
        var session: String?
        var started: Date
    }

    /// What the plugins last told of pull requests, each by its id.
    @ObservationIgnored private var reports: [String: (name: String, report: PullRequestReport)] = [:]
    /// The plugins that keep up with pull requests now, by their ids. Without
    /// any, those listed stay, and nothing is said of how they stand.
    private(set) var pullPlugins: Set<String>?
    /// The commands that publish from a working tree besides git's own, as those plugins' manifests list them.
    private(set) var publishCommands: [[String]] = []
    var keepsPulls: Bool { pullPlugins?.isEmpty != true }
    /// Has the plugins look at all the pull requests of a pane's agent, and
    /// returns once they have.
    @ObservationIgnored var refreshPulls: (String) async -> Void = { _ in }
    /// Which turn the last commands were run in, by the ids of the events that
    /// told the plugins of them, oldest first.
    @ObservationIgnored private var commandTurns: [(event: String, pane: String, session: String, turn: Int?)] = []
    /// Commands that run in the background, oldest first: the plugins are told
    /// of each once it is over, as the work of the turn that started it.
    @ObservationIgnored private var backgroundCommands: [BackgroundCommand] = []

    private struct BackgroundCommand {
        var task: String
        var told: PluginEvent
        var session: String?
        var turn: Int?
        /// Which subagent started it.
        var subagent: String?
        var outputPath: String?
    }
    /// When they were last checked, for the few views that show it.
    let checks = PullRequestChecks()
    /// The branches each pane's session worked in, by pane.
    @ObservationIgnored private var sessionBranches: [String: SessionBranches] = [:]
    /// Tells idle sessions what became of the pull requests they opened.
    @ObservationIgnored let pullWatch: PullRequestWatch
    /// Tells the plugins what the agents do.
    @ObservationIgnored let feed = PluginFeed()
    @ObservationIgnored private var folders = FolderReadings()
    /// For the tests, which have to know when git has said all it was asked.
    var isAskingGit: Bool { !gitLoading.isEmpty || !pullsLoading.isEmpty }
    /// Finds the sessions' tickets.
    @ObservationIgnored let tickets: TicketFinder
    /// Shows the Accounts page of Settings, where the user signs in to what has pull requests.
    @ObservationIgnored var showAccounts: (() -> Void)?
    /// Why a plugin with pull requests was not given its sign-in, though the user is signed in.
    @ObservationIgnored var signInTrouble: () -> SignInTrouble? = { nil }
    /// The messages of the organizations' refusals whose note the user has dismissed.
    private var dismissedTroubles: Set<String> {
        didSet { defaults?.set(dismissedTroubles.sorted(), forKey: Self.dismissedTroublesKey) }
    }
    private static let dismissedTroublesKey = "dismissedPullRequestTroubles"
    /// The messages of the notes on a sign-in that is wanting which the user has
    /// dismissed. Apart from the refusals: these end when pull requests load
    /// again, whatever this run saw before.
    private var dismissedSignInNotes: Set<String> {
        didSet { defaults?.set(dismissedSignInNotes.sorted(), forKey: Self.dismissedSignInNotesKey) }
    }
    private static let dismissedSignInNotesKey = "dismissedSignInNotes"
    /// Every window's workspaces, as the Agents panel groups by them.
    private(set) var groups: [PaneGroup] = []
    /// Whether the Agents panels list the agents under their workspaces: they
    /// do until the user says otherwise.
    var groupsByWorkspace = true {
        didSet { defaults?.set(groupsByWorkspace, forKey: Self.groupsByWorkspaceKey) }
    }
    private static let groupsByWorkspaceKey = "agentsGroupedByWorkspace"
    /// The workspaces whose agents the grouped Agents panels hide, by id;
    /// `noWorkspace` for the agents that are in none.
    private var foldedGroups: Set<String> = [] {
        didSet { defaults?.set(foldedGroups.sorted(), forKey: Self.foldedGroupsKey) }
    }
    private static let foldedGroupsKey = "agentsFoldedWorkspaces"
    private static let noWorkspace = "none"
    /// The sessions that worked on a branch that was pushed, for which no
    /// pull request was found.
    private var pushedSessions: Set<String> = []
    /// The sessions whose pull requests could not be looked up for want of a
    /// sign-in, with what the plugin said of it.
    private var signedOutSessions: [String: PullRequestReport.Trouble] = [:]
    /// The organizations that kept a session's pull requests from being looked
    /// up, by session.
    private var refusals: [String: [PullRequestRefusal]] = [:]

    /// `defaults` remembers each model's context window and the note
    /// dismissed, and `archive` is where turns are saved; neither in tests
    /// unless given.
    init(
        defaults: UserDefaults? = nil, archive: URL? = nil, usage: UsageRecorder? = nil
    ) {
        self.defaults = defaults
        self.archive = archive
        self.usage = usage
        pullWatch = PullRequestWatch(defaults: defaults)
        tickets = TicketFinder(defaults: defaults)
        dismissedTroubles = Self.dismissedTroubles(in: defaults)
        dismissedSignInNotes = Set(defaults?.stringArray(forKey: Self.dismissedSignInNotesKey) ?? [])
        groupsByWorkspace = defaults?.object(forKey: Self.groupsByWorkspaceKey) as? Bool ?? true
        foldedGroups = Set(defaults?.stringArray(forKey: Self.foldedGroupsKey) ?? [])
        roster.knownWindows = (defaults?.dictionary(forKey: Self.windowsKey) as? [String: Int]) ?? [:]
        tickets.agents = { [weak self] in self?.roster.agents ?? [] }
        tickets.change = { [weak self] in self?.change($0) }
        tickets.onShown = { [weak self] in self?.tellPlugins() }
        pullWatch.agent = { [weak self] in self?.roster[$0] }
        pullWatch.answer = { [weak self] in self?.answer(of: $0) }
        pullWatch.onChange = { [weak self] in self?.tellPlugins() }
    }
    /// Git's view of the working tree each agent works in, by pane id; none
    /// outside a repository.
    private(set) var git: [String: AgentGit] = [:]
    @ObservationIgnored private var gitAsked: [String: Date] = [:]
    /// How the pull requests the sessions worked on stand, by URL, as
    /// their plugin last said.
    private(set) var pulls: [String: PullRequest] = [:]
    /// The new URLs of pull requests that have moved, by their old ones, to
    /// correct saved sessions with.
    @ObservationIgnored private var movedPulls: [String: String] = [:]
    @ObservationIgnored private var pullsAsked: [String: Date] = [:]
    @ObservationIgnored private var pullsLoading: Set<String> = []
    /// The panes to ask again once the search running for them ends.
    @ObservationIgnored private var pullsAgain: Set<String> = []
    @ObservationIgnored private var gitLoading: Set<String> = []
    /// The panes to ask git about again once it has answered: their agents
    /// went to another working tree meanwhile.
    @ObservationIgnored private var gitAgain: Set<String> = []
    /// The directory each pane's session was last in, and the folder it last
    /// wrote a file in.
    @ObservationIgnored private var lastDirectory: [String: String] = [:]
    @ObservationIgnored private var lastWritten: [String: String] = [:]
    @ObservationIgnored private var usageAsked: [String: Date] = [:]
    /// How large each pane's transcript was at its last read, while its
    /// session has no name.
    @ObservationIgnored private var usageSizes: [String: Int] = [:]
    /// Each pane's transcript reader, which goes on from where it stopped.
    @ObservationIgnored private var contextReaders: [String: ContextReader] = [:]
    /// Each pane's latest read of its transcript, which the next waits for.
    @ObservationIgnored private var usageReads: [String: Task<Void, Never>] = [:]
    /// An agent's git snapshots, one after another, so a turn's end is never
    /// taken before its start. Those still to come when it goes are for it,
    /// not for the next agent in its pane.
    @MainActor private final class SnapshotQueue {
        var latest: Task<Void, Never>?
        /// The roster with the agent as it went; nil while it is there.
        var left: AgentRoster?
    }
    /// The queue of each pane's agent.
    @ObservationIgnored private var snapshots: [String: SnapshotQueue] = [:]
    /// When a running turn's changes were last looked at, by pane.
    @ObservationIgnored private var snapshotAsked: [String: Date] = [:]
    /// The folders the running turn has been seen working in, by pane, so
    /// each is looked up in git once a turn.
    @ObservationIgnored private var seenFolders: [String: Set<String>] = [:]
    /// The paths and commands the running turn's tools were given, by
    /// pane: a worktree that appears during the turn is the turn's only
    /// when one of them names it, or the turn writes in it.
    @ObservationIgnored private var commands: [String: [String]] = [:]
    /// How many of a turn's commands are kept; the oldest go first.
    nonisolated static let commandLimit = 500
    @ObservationIgnored private var listener: AgentListener?
    /// The hooks waiting for an answer, by request id.
    @ObservationIgnored private var replies: [String: AgentReply] = [:]
    /// Whether the user is looking at a pane right now. An agent that comes
    /// to need them there does not call for them.
    @ObservationIgnored var isWatched: (String) -> Bool = { _ in false }
    /// Called when the set of panes whose agent calls for the user changes.
    @ObservationIgnored var onAttentionChange: () -> Void = {}
    /// Called when anything about any agent changes.
    @ObservationIgnored var onChange: () -> Void = {}
    /// Called with an agent that has just come to need the user, unwatched.
    @ObservationIgnored var onNeedsUser: (Agent) -> Void = { _ in }

    /// Called when a second copy of the app was started, which leaves it to this one.
    @ObservationIgnored var onShow: () -> Void = {}

    // MARK: Claude without its hooks

    @ObservationIgnored private var silence = SilentClaudes()
    /// The panes where Claude runs and its hooks have reported nothing.
    private(set) var silentPanes: [String] = []
    /// Whether the user has put the note about them away, for this run of the app.
    private(set) var isSilenceDismissed = false

    /// Takes the panes that run Claude now, looked at every few seconds.
    func look(atPanesRunningClaude panes: [String], at date: Date = Date()) {
        silence.look(running: panes, reporting: Set(roster.agents.map(\.paneID)), at: date)
        guard silence.panes != silentPanes else { return }
        for pane in silence.panes where !silentPanes.contains(pane) {
            ShellIntegration.standard.log("agent silent pane=\(pane)")
        }
        silentPanes = silence.panes
    }

    func dismissSilence() { isSilenceDismissed = true }

    func start() {
        startSweeping()
        startIndexing()
    }

    /// Takes the hooks' reports at `socket`, and opens it again when its file
    /// is gone. Without the socket the panes still work; the agent list only
    /// stays empty.
    func listen(at socket: URL) throws {
        if let listener, listener.hasSocketFile { return }
        let show: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.onShow() } }
        listener = try AgentListener(path: socket.path, onShow: show) { [weak self] event, reply in
            Task { @MainActor in
                guard let self else { return }
                self.apply(event, reply: reply)
            }
        }
    }

    /// The app is quitting: a copy started from here on waits until it has.
    func willQuit() { listener?.willQuit() }

    /// Every window's workspaces in order, each with its tabs' panes; the
    /// agents follow that order.
    func setGroups(_ groups: [PaneGroup]) {
        if self.groups != groups { self.groups = groups }
        change { $0.paneOrder = groups.flatMap(\.panes) }
        // A tab on its way to another window is in none for a moment.
        if knowsPanes { Task { keepOnlyKnownPanes() } }
    }

    /// Whether every pane there is is in the groups: not before the windows
    /// are back after a launch. From then on there are no agents without a
    /// pane. A session in the background goes on when its pane closes.
    var knowsPanes = false {
        didSet { keepOnlyKnownPanes() }
    }

    private func keepOnlyKnownPanes() {
        guard knowsPanes else { return }
        let known = Set(roster.paneOrder)
        guard roster.agents.contains(where: { !known.contains($0.paneID) }) else { return }
        change { roster in
            for agent in roster.agents where !known.contains(agent.paneID) { roster.remove(paneID: agent.paneID) }
        }
    }

    /// The rows of the agents' details that the user has opened, so that they
    /// are as they were once their tab is on show again. Not saved.
    private(set) var openFolds: Set<DetailFold> = []

    /// Opens rows or folds them, and forgets those of sessions that are over.
    func set(_ fold: DetailFold, isOpen: Bool) {
        var open = openFolds.filter { roster[$0.pane].map(\.sessionID) == $0.session }
        if isOpen { open.insert(fold) } else { open.remove(fold) }
        openFolds = open
    }

    /// Whether the grouped Agents panels hide a workspace's agents; nil is
    /// the group of those in no workspace.
    func isFolded(_ group: WorkspaceID?) -> Bool { foldedGroups.contains(Self.foldKey(group)) }

    /// Hides a workspace's agents or shows them again, and forgets the
    /// workspaces that are gone.
    func toggleFolded(_ group: WorkspaceID?) {
        let known = Set(groups.map { Self.foldKey($0.id) } + [Self.noWorkspace])
        foldedGroups = foldedGroups.intersection(known).symmetricDifference([Self.foldKey(group)])
    }

    private static func foldKey(_ group: WorkspaceID?) -> String { group?.rawValue.uuidString ?? noWorkspace }

    func apply(_ event: AgentEvent, reply: AgentReply? = nil, at date: Date = Date()) {
        if knowsPanes, !roster.paneOrder.contains(event.paneID) { return }
        if event.name == AgentEvent.newsWait {
            // No report: the roster is not to hear of it.
            if let reply { pullWatch.wait(pane: event.paneID, session: event.sessionID, reply: reply) }
            return
        }
        if let id = event.requestID, let reply { replies[id] = reply }
        if event.name == "SessionStart" {
            ShellIntegration.standard.log(
                "agent start pane=\(event.paneID) source=\(event.reason ?? "none") model=\(event.model ?? "none") "
                    + "tokens=\(event.contextTokens.map(String.init) ?? "none")")
        }
        if silentPanes.contains(event.paneID) { silentPanes.removeAll { $0 == event.paneID } }
        change { roster in
            let called = roster[event.paneID]?.needsAttention ?? false
            roster.apply(event, at: date)
            guard let agent = roster[event.paneID], agent.needsAttention, !called else { return }
            if isWatched(agent.paneID) {
                roster.markSeen(paneID: agent.paneID)
            } else {
                onNeedsUser(agent)
            }
        }
        // After the roster, so that the context has the session by then.
        if let told = PluginFeed.event(event, at: date) {
            let session = event.sessionID ?? roster[event.paneID]?.sessionID
            if told.name == .commandFinished, let task = event.startedTask {
                backgroundCommands.append(.init(
                    task: task.id, told: told, session: session, turn: roster.turn(of: event), subagent: event.subagentID,
                    outputPath: event.taskOutputPath))
                // Not every one is heard of again, such as those of a Claude that has quit.
                if backgroundCommands.count > 1000 { backgroundCommands.removeFirst(500) }
            } else {
                tell(told, session: session, turn: roster.turn(of: event))
            }
        }
        tellOfBackgroundCommands(endedBy: event, at: date)
        if let usage, let session = event.sessionID ?? roster[event.paneID]?.sessionID,
            let count = SessionTime(counting: event)
        {
            usage.add(count, session: session, directory: event.directory, at: date)
        }
        // Git and the transcript are asked at the ends of a turn, and now
        // and then during one.
        let ends = ["SessionStart", "Stop", "StopFailure", "Interrupt"].contains(event.name)
        loadUsage(pane: event.paneID, now: ends, at: date)
        // The name is in the transcript, which Claude makes only just after
        // it reports a session's first prompt. A turn with no tool calls has
        // no event to read it at before its end.
        let awaitsName = event.name == "UserPromptSubmit" && roster[event.paneID]?.sessionName == nil
        if awaitsName || ends && (event.name != "SessionStart" || event.reason == "compact") {
            loadLateUsage(pane: event.paneID)
        }
        loadSubagent(event)
        loadGit(pane: event.paneID, now: ends, at: date)
        loadPulls(pane: event.paneID, now: ends, at: date)
        snapshot(after: event, at: date)
        noteWorktree(after: event)
        if let prompt = event.askedByUser, let agent = roster[event.paneID], let session = agent.sessionID {
            tickets.look(inPrompt: prompt, folder: agent.directory, session: session, pane: event.paneID)
        }
        if ends {
            tickets.retry(pane: event.paneID)
        }
    }

    /// Tells the plugins what happened, and keeps which turn a command was run in.
    private func tell(_ told: PluginEvent, session: String?, turn: Int?) {
        // Before it goes, as a plugin may say at once what the command has opened.
        if told.name == .commandFinished, let pane = told.agent, let session {
            commandTurns.append((told.id, pane, session, turn))
            if commandTurns.count > 1000 { commandTurns.removeFirst(500) }
        }
        feed.onEvent(told)
    }

    /// Tells the plugins of the background commands that are over. Claude hears
    /// so of the session's own, also in the middle of a turn. Of a subagent's
    /// there is no word: they are gone from the list of what still runs.
    private func tellOfBackgroundCommands(endedBy event: AgentEvent, at date: Date) {
        guard !backgroundCommands.isEmpty else { return }
        if event.name == "UserPromptSubmit" {
            for ended in Agent.TaskNotification.all(in: event.prompt ?? "") {
                let outcome: PluginEvent.Outcome =
                    ended.status == "completed" ? .finished : ended.status == "failed" ? .failed : .interrupted
                tellOfBackgroundCommands(outcome, outputPath: ended.outputPath, at: date) {
                    $0.task == ended.taskID && $0.told.agent == event.paneID
                }
            }
        } else if let running = event.backgroundTasks.map({ Set($0.map(\.id)) }) {
            // How it ended is not said: what it printed has to tell.
            tellOfBackgroundCommands(.finished, outputPath: nil, at: date) { command in
                guard let subagent = command.subagent, command.told.agent == event.paneID, !running.contains(command.task)
                else { return false }
                // One that still runs may have work that only its own list has.
                return event.subagentID.map { $0 == subagent } ?? !running.contains(subagent)
            }
        }
    }

    private func tellOfBackgroundCommands(
        _ outcome: PluginEvent.Outcome, outputPath: String?, at date: Date, where isOver: (BackgroundCommand) -> Bool
    ) {
        let over = backgroundCommands.filter(isOver)
        backgroundCommands.removeAll(where: isOver)
        for command in over {
            var told = command.told
            told.time = date.timeIntervalSince1970
            told.outcome = outcome
            let path = outputPath ?? command.outputPath
            Task { [weak self] in
                told.output = await Task.detached(priority: .utility) { path.flatMap { Agent.TaskNotification.output(at: $0) } }.value
                self?.tell(told, session: command.session, turn: command.turn)
            }
        }
    }

    /// The least time between two looks at a running turn's changes.
    static let snapshotInterval: TimeInterval = 5
    /// A look at a running turn's changes put off until the interval is up, by pane.
    @ObservationIgnored private var catchUps: [String: Task<Void, Never>] = [:]

    /// The tools that can change files, after which a running turn's
    /// changes are looked at again.
    private static let changingTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "Bash"]

    /// Takes the git snapshots a turn's changes are told from: when it
    /// begins, when it comes to another repository, now and then while it
    /// runs, and when it ends.
    private func snapshot(after event: AgentEvent, at date: Date) {
        let pane = event.paneID
        guard let agent = roster[pane], let turn = agent.turns.last else { return }
        if event.name == "UserPromptSubmit" {
            // A turn left open, which this prompt has closed.
            if let previous = agent.turns.dropLast().last, previous.ended == date {
                enqueueChanges(pane: pane, turn: previous.id)
            }
            beginSnapshots(pane: pane, turn: turn.id, directory: agent.directory, known: agent.roots, at: date)
            return
        }
        guard turn.isRunning || turn.ended == date else { return }
        // Where the work goes: the session's folder, and the file a tool writes.
        var folders = [event.directory].compactMap { $0 }
        if let tool = event.toolName, Agent.ToolCall.fileTools.contains(tool), let path = event.toolDetail, path.hasPrefix("/") {
            folders.append((path as NSString).deletingLastPathComponent)
        }
        for folder in folders where seenFolders[pane, default: []].insert(folder).inserted {
            enqueueSnapshot(pane: pane) { agent in
                guard let root = GitSnapshot.root(of: folder),
                    let known = await agent()?.turns.first(where: { $0.id == turn.id })
                else { return nil }
                // The write that brought the turn here may have landed already.
                let isKnown = known.snapshots.contains { $0.root == root }
                // When git fails, `enqueueChanges` tries again.
                let arrival = isKnown ? nil : GitSnapshot.arrival(in: root, since: known.started)
                return { roster in
                    if let arrival {
                        let unsure = arrival.unsure.isEmpty ? nil : arrival.unsure
                        roster.note(root: root, before: arrival.before, unsure: unsure, turn: turn.id, paneID: pane)
                    }
                    roster.touch(root: root, turn: turn.id, paneID: pane)
                    roster.work(in: root, turn: turn.id, paneID: pane)
                }
            }
        }
        // A command that names a working tree may have changed it, whatever
        // folder the session is in. Its branch is the session's work only
        // when the command commits there, takes commits over or pushes from it.
        if turn.isRunning, let input = event.toolInput {
            commands[pane, default: []].append(input)
            if let count = commands[pane]?.count, count > Self.commandLimit {
                commands[pane]?.removeFirst(count - Self.commandLimit)
            }
            let publishing = publishCommands
            enqueueSnapshot(pane: pane) { agent in
                guard let known = await agent()?.turns.first(where: { $0.id == turn.id }) else { return nil }
                let named = known.snapshots.map(\.root).filter { !known.touched.contains($0) && GitSnapshot.names($0, in: input) }
                let published = known.snapshots.map(\.root).filter {
                    GitSnapshot.publishes(from: $0, in: input, commands: publishing)
                }
                guard !named.isEmpty || !published.isEmpty else { return nil }
                let linked = published.filter(GitSnapshot.isLinked)
                return { roster in
                    for root in linked { roster.note(worktree: root, session: known.sessionID, paneID: pane) }
                    for root in named { roster.touch(root: root, turn: turn.id, paneID: pane) }
                    for root in published { roster.work(in: root, turn: turn.id, paneID: pane) }
                }
            }
        }
        switch event.name {
        case "PostToolUse", "PostToolUseFailure":
            guard turn.isRunning, event.toolName.map(Self.changingTools.contains) == true else { return }
            if let asked = snapshotAsked[pane], date.timeIntervalSince(asked) < Self.snapshotInterval {
                // Too soon: look once the interval is up, so the last of a
                // burst of edits shows even if the turn then goes quiet.
                guard catchUps[pane] == nil else { return }
                let wait = Self.snapshotInterval - date.timeIntervalSince(asked)
                catchUps[pane] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard let self, !Task.isCancelled else { return }
                    self.catchUps[pane] = nil
                    guard self.roster[pane]?.turns.last.map({ $0.id == turn.id && $0.isRunning }) == true else { return }
                    self.snapshotAsked[pane] = Date()
                    self.enqueueChanges(pane: pane, turn: turn.id)
                }
                return
            }
            snapshotAsked[pane] = date
            enqueueChanges(pane: pane, turn: turn.id)
        case "Stop", "StopFailure", "Interrupt", "SessionStart":
            // Only when this event is what ended the turn.
            guard turn.ended == date else { return }
            enqueueChanges(pane: pane, turn: turn.id)
        default:
            break
        }
    }

    /// Notes the linked working tree a session goes to or writes a file in.
    /// Those it commits in, pushes from or makes are found in its commands.
    private func noteWorktree(after event: AgentEvent) {
        let pane = event.paneID
        guard let agent = roster[pane] else { return }
        var folders: [String] = []
        var moved: String?
        // A subagent can have a directory of its own: that is no move.
        if event.subagentID == nil, let directory = event.directory {
            // A session started or resumed somewhere works there, whatever it
            // did before. One first heard of partway through has not moved.
            let begins = event.name == "SessionStart" && ["startup", "resume"].contains(event.reason)
            if begins || lastDirectory[pane].map({ $0 != directory }) == true {
                folders.append(directory)
                moved = directory
            }
            lastDirectory[pane] = directory
        }
        if let tool = event.toolName, Agent.ToolCall.fileTools.contains(tool), let path = event.toolDetail, path.hasPrefix("/") {
            let folder = (path as NSString).deletingLastPathComponent
            if lastWritten[pane] != folder || !folders.isEmpty { folders.append(folder) }
            lastWritten[pane] = folder
        } else if !folders.isEmpty {
            // Writing where it wrote before is then a move back.
            lastWritten[pane] = nil
        }
        guard !folders.isEmpty else { return }
        let session = agent.sessionID
        // A tree of a subagent's own is not where the session works.
        let own = event.subagentID == nil ? nil : event.directory
        enqueueSnapshot(pane: pane) { [folders, moved] _ in
            let repository = moved.flatMap(GitSnapshot.repository)
            let ownRoot = own.flatMap(GitSnapshot.root)
            let trees = folders.compactMap(GitSnapshot.root).filter { $0 != ownRoot && GitSnapshot.isLinked($0) }
            guard !trees.isEmpty || repository != nil else { return nil }
            return { roster in
                if let repository { roster.note(movedTo: repository, paneID: pane) }
                for tree in trees { roster.note(worktree: tree, session: session, paneID: pane) }
            }
        }
    }

    /// The most working trees a turn snapshots as it begins.
    nonisolated static let worktreeLimit = 12

    /// Snapshots, as a turn begins, the repository its session is in, every
    /// one the agent's earlier turns worked in, and every other working tree
    /// of theirs: a shell command can change any of them without the
    /// session ever going there.
    private func beginSnapshots(pane: String, turn: Int, directory: String?, known: [String], at date: Date) {
        snapshotAsked[pane] = date
        seenFolders[pane] = Set([directory].compactMap { $0 })
        commands[pane] = []
        // The agent's own tree first, and alone: its first edit may come
        // in moments, and the turn's start must be taken before it.
        enqueueSnapshot(pane: pane) { _ in
            let clock = ContinuousClock.now
            guard let here = directory.flatMap(GitSnapshot.root), let before = GitSnapshot.take(in: here) else { return nil }
            Self.log("start", pane: pane, trees: 1, since: clock)
            return { roster in
                roster.note(root: here, before: before, turn: turn, paneID: pane)
                roster.touch(root: here, turn: turn, paneID: pane)
                roster.work(in: here, turn: turn, paneID: pane)
            }
        }
        // Then every other tree the agent may come to: its repositories'
        // other worktrees, and those it worked in before.
        enqueueSnapshot(pane: pane) { _ in
            let clock = ContinuousClock.now
            let here = directory.flatMap(GitSnapshot.root)
            var roots = [here].compactMap { $0 }
            for root in known.reversed() where !roots.contains(root) && FileManager.default.fileExists(atPath: root) {
                roots.append(root)
            }
            var worktrees = Set<String>()
            for root in roots {
                for tree in GitSnapshot.worktrees(of: root) {
                    worktrees.insert(tree)
                    if !roots.contains(tree) { roots.append(tree) }
                }
            }
            let others = roots.prefix(Self.worktreeLimit).filter { $0 != here }
            let taken = others.compactMap { root in GitSnapshot.take(in: root).map { (root, $0) } }
            if !others.isEmpty { Self.log("worktrees", pane: pane, trees: others.count, since: clock) }
            let seen = worktrees
            return { roster in
                for (root, before) in taken { roster.note(root: root, before: before, turn: turn, paneID: pane) }
                roster.noteLooked(turn: turn, worktrees: seen, paneID: pane)
            }
        }
    }

    /// Puts how long a turn's snapshots took in the restore log: the start,
    /// the end, and any other that was slow. There to tell what they cost
    /// in a large repository.
    nonisolated private static func log(
        _ what: String, pane: String, trees: Int, since start: ContinuousClock.Instant, skipped: Int = 0, always: Bool = true
    ) {
        let elapsed = ContinuousClock.now - start
        guard always || elapsed >= .seconds(1) || skipped > 0 else { return }
        let ms = Int(elapsed / .milliseconds(1))
        ShellIntegration.standard.log(
            "snapshot \(what) pane=\(pane) trees=\(trees) ms=\(ms)" + (skipped > 0 ? " skipped=\(skipped)" : ""))
    }

    /// Looks at what a turn has changed in each of its repositories, and in
    /// any working tree made since it began.
    private func enqueueChanges(pane: String, turn: Int) {
        let commands = self.commands[pane] ?? []
        let publishing = publishCommands
        enqueueSnapshot(pane: pane) { agent in
            // The turn's parts are known by now: the snapshots run in order.
            guard let started = await agent().flatMap({ agent in
                (agent.turns + agent.clearedTurns).first { $0.id == turn }
            }) else { return nil }
            var parts = started.parts
            var made: [Agent.Turn.Part] = []
            var listed = Set(started.snapshots.map(\.root))
            // Git fails when a file goes away under it, such as the temporary
            // one of a save: those it could not snapshot when the turn came.
            let missed = started.touched.subtracting(listed).sorted().compactMap { root in
                GitSnapshot.arrival(in: root, since: started.started).map {
                    Agent.Turn.Part(root: root, before: $0.before, unsure: $0.unsure.isEmpty ? nil : $0.unsure)
                }
            }
            listed.formUnion(missed.map(\.root))
            parts += missed
            if started.looked {
                for part in started.snapshots {
                    for tree in GitSnapshot.worktrees(of: part.root)
                    where !started.worktrees.contains(tree) && !listed.contains(tree) {
                        // Another session may add one while this turn runs:
                        // only one this turn's commands named is its own.
                        // One it wrote in is in its snapshots already.
                        guard commands.contains(where: { GitSnapshot.names(tree, in: $0) }),
                            let before = GitSnapshot.creation(of: tree)
                        else { continue }
                        listed.insert(tree)
                        made.append(Agent.Turn.Part(root: tree, before: before))
                    }
                }
                parts += made
            }
            let clock = ContinuousClock.now
            var skipped = 0
            let found = parts.compactMap { part -> (String, String, [GitSnapshot.File])? in
                // A working tree removed since shows no change of its own.
                guard FileManager.default.fileExists(atPath: part.root) else { return (part.root, part.before, []) }
                guard let after = GitSnapshot.snapshot(in: part.root),
                    var files = GitSnapshot.changes(from: part.before, to: after.tree, in: part.root)
                else { return nil }
                // A file too large to be in the snapshots, changed during
                // the turn, still counts: with no diff.
                let large = after.skipped.filter { $0.value >= started.started }.keys.sorted()
                if !large.isEmpty {
                    skipped += large.count
                    files.removeAll { large.contains($0.path) }
                    files += large.map { GitSnapshot.File(path: $0, added: nil, deleted: nil, isTooLarge: true) }
                    files.sort { $0.path < $1.path }
                }
                return (part.root, after.tree, files)
            }
            Self.log(
                started.ended == nil ? "during" : "end", pane: pane, trees: parts.count, since: clock, skipped: skipped,
                always: started.ended != nil)
            let added = made
            // Its commands ran before it was known to be there.
            let published = Set(made.map(\.root)).filter { root in
                commands.contains { GitSnapshot.publishes(from: root, in: $0, commands: publishing) }
            }
            return { roster in
                for part in missed {
                    roster.note(root: part.root, before: part.before, unsure: part.unsure, turn: turn, paneID: pane)
                }
                for part in added {
                    roster.note(root: part.root, before: part.before, turn: turn, paneID: pane)
                    roster.touch(root: part.root, turn: turn, paneID: pane)
                    // One it has worked in since is known, and in its place.
                    roster.note(worktree: part.root, isLatest: false, session: started.sessionID, paneID: pane)
                    if published.contains(part.root) { roster.work(in: part.root, turn: turn, paneID: pane) }
                }
                for (root, after, files) in found {
                    roster.note(after: after, files: files, root: root, turn: turn, paneID: pane)
                }
            }
        }
    }

    /// Runs `work` off the main thread after the pane's earlier snapshots,
    /// then applies what it gives to the roster. `work` is given a way to ask
    /// for the agent as it is by then, also once it has left the roster.
    private func enqueueSnapshot(
        pane: String,
        _ work: @escaping @Sendable (_ agent: @Sendable () async -> Agent?) async -> (@Sendable (inout AgentRoster) -> Void)?
    ) {
        let queue = snapshots[pane] ?? SnapshotQueue()
        snapshots[pane] = queue
        let previous = queue.latest
        queue.latest = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard let apply = await work({ [weak self] in await self?.agent(in: pane, of: queue) }) else { return }
            await self?.applySnapshot(apply, of: queue)
        }
    }

    private func agent(in pane: String, of queue: SnapshotQueue) -> Agent? { (queue.left ?? roster)[pane] }

    private func applySnapshot(_ apply: (inout AgentRoster) -> Void, of queue: SnapshotQueue) {
        if queue.left == nil { change(apply) } else { apply(&queue.left!) }
    }

    /// Reads the transcript for the model and how full the context is, which
    /// the hooks do not say. By itself, not behind git: a large repository
    /// takes git a while, and a resumed session has nothing else to show.
    /// With `now` false, not within 15 seconds of the last read, unless the
    /// session has no name yet and its transcript has grown: a long command
    /// or an open permission request may be the turn's last event for a while.
    /// How long each pane's transcript was when it was last read.
    @ObservationIgnored private var readSizes: [String: Int] = [:]

    /// Reads the transcripts that grew while their session was not at work.
    /// Claude writes a new name there at once, and no hook tells of it.
    func lookForNewNames() {
        for agent in roster.agents where agent.state != .working {
            guard let transcript = agent.transcriptPath, let size = Self.size(ofFile: transcript),
                size != readSizes[agent.paneID]
            else { continue }
            loadUsage(pane: agent.paneID, now: true, at: Date())
        }
    }

    private func loadUsage(pane: String, now: Bool, at date: Date) {
        guard let agent = roster[pane], let transcript = agent.transcriptPath else { return }
        let size = agent.sessionName == nil ? Self.size(ofFile: transcript) : nil
        if !now, let asked = usageAsked[pane], date.timeIntervalSince(asked) < 15,
            agent.sessionName != nil || size == usageSizes[pane]
        { return }
        usageAsked[pane] = date
        usageSizes[pane] = size
        readSizes[pane] = Self.size(ofFile: transcript)
        let previous = usageReads[pane]
        usageReads[pane] = Task.detached(priority: .utility) { [weak self] in
            // After the last read is done, so this one goes on from there.
            await previous?.value
            var reader = await self?.contextReaders[pane].flatMap { $0.path == transcript ? $0 : nil }
                ?? ContextReader(path: transcript)
            reader.read()
            let usage = TranscriptUsage(path: transcript)
            await self?.loadedUsage(pane, transcript, usage, reader)
        }
    }

    /// When a transcript is looked at again after a turn's end, or after a
    /// prompt to a session with no name yet, in seconds from one look to the next.
    private static let lateLooks = [0.25, 0.75, 2]
    /// The looks still to come after each pane's latest turn.
    @ObservationIgnored private var lateUsage: [String: Task<Void, Never>] = [:]

    /// Reads the transcript again when it grows just after a turn's end, a
    /// compaction or a prompt: Claude may report each before it has written
    /// it down.
    private func loadLateUsage(pane: String) {
        lateUsage[pane]?.cancel()
        guard let transcript = roster[pane]?.transcriptPath else { return }
        var size = Self.size(ofFile: transcript)
        lateUsage[pane] = Task { [weak self] in
            for wait in Self.lateLooks {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, let self, self.roster[pane]?.transcriptPath == transcript else { return }
                let now = Self.size(ofFile: transcript)
                guard now != size else { continue }
                size = now
                self.loadUsage(pane: pane, now: true, at: Date())
            }
            self?.lateUsage[pane] = nil
        }
    }

    private static func size(ofFile path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue
    }

    /// The subagents whose files are being read.
    @ObservationIgnored private var subagentsLoading: Set<String> = []

    /// Reads what Claude's file on a subagent says of it. The file is not
    /// there yet when the subagent starts, so it is looked for as the
    /// subagent works and as it stops, until it has been read.
    private func loadSubagent(_ event: AgentEvent) {
        let pane = event.paneID
        guard event.name != "SubagentStart", let id = event.subagentID, let transcript = event.transcriptPath,
            let known = roster[pane]?.subagent(id),
            known.description == nil, known.model == nil, subagentsLoading.insert(id).inserted
        else { return }
        Task.detached(priority: .utility) { [weak self] in
            let file = SubagentFile(subagent: id, transcript: transcript)
            await self?.loadedSubagent(file, id: id, pane: pane)
        }
    }

    private func loadedSubagent(_ file: SubagentFile?, id: String, pane: String) {
        subagentsLoading.remove(id)
        guard let file else { return }
        change { $0.note(file, subagent: id, paneID: pane) }
    }

    private func loadedUsage(_ pane: String, _ transcript: String, _ usage: TranscriptUsage?, _ reader: ContextReader) {
        // The pane's agent is gone: so is its reader.
        guard roster[pane] != nil else {
            contextReaders[pane] = nil
            return
        }
        // A `/clear` while it was read moved the agent on to another session.
        guard roster[pane]?.transcriptPath == transcript else { return }
        contextReaders[pane] = reader
        change {
            if let usage { $0.note(usage, paneID: pane) }
            $0.note(context: reader.breakdown, paneID: pane)
            $0.note(compactions: reader.compactions, paneID: pane)
        }
    }

    /// Asks git about the working tree an agent works in: the latest linked
    /// one its session worked in that is still there, else its directory.
    private func loadGit(pane: String, now: Bool, at date: Date) {
        guard let agent = roster[pane], let directory = agent.directory else {
            show(nil, pane: pane)
            return
        }
        if !now, let asked = gitAsked[pane], date.timeIntervalSince(asked) < 15 { return }
        guard !gitLoading.contains(pane) else { return }
        gitAsked[pane] = date
        gitLoading.insert(pane)
        let known = git[pane]
        let asked = Date()
        Task.detached(priority: .utility) { [weak self] in
            let place = agent.currentWorktree ?? directory
            var loaded = GitStatus.load(directory: place).map(AgentGit.init)
            if let facts = loaded {
                loaded?.progress = BranchProgress.load(in: facts.root)
                if known?.branchName == facts.branchName, known?.root == facts.root {
                    loaded?.pull = known?.pull
                    loaded?.pullTrouble = known?.pullTrouble
                }
                if let branch = facts.branchName {
                    // The default branch has no pull request of its own.
                    let isDefault = NewWorktree.base(in: facts.root) == "origin/\(branch)"
                    loaded?.isDefaultBranch = isDefault
                }
                if facts.branchName == nil || loaded?.isDefaultBranch == true {
                    loaded?.pull = nil
                    loaded?.pullTrouble = nil
                }
            }
            await self?.loadedGit(pane, loaded, at: asked)
        }
    }

    /// The branches a session's turns worked in.
    private struct SessionBranches: Sendable {
        var session: String?
        /// Those that can have a pull request, by the folder each is checked out in.
        var branches: [(name: String, folder: String)] = []
        /// The working trees that are still there, with whatever branch.
        var folders: [PluginContext.Folder] = []
        /// When git was asked about them.
        var asked = Date()
    }

    /// Finds the branches the session's turns worked in, for the plugins to
    /// find their pull requests. Runs git, so once a minute at most, but for `now`.
    func loadPulls(pane: String, now: Bool, at date: Date = Date()) {
        guard let agent = roster[pane] else { return }
        if !now, let asked = pullsAsked[pane], date.timeIntervalSince(asked) < 60 { return }
        guard !pullsLoading.contains(pane) else {
            if now { pullsAgain.insert(pane) }
            return
        }
        pullsAsked[pane] = date
        pullsLoading.insert(pane)
        let roots = agent.sessionRoots
        let session = agent.sessionID
        if let session { tickets.look(inBranchesOf: roots, session: session, pane: pane) }
        let asked = Date()
        Task.detached(priority: .utility) { [weak self] in
            var found = SessionBranches(session: session, asked: asked)
            for root in roots where FileManager.default.fileExists(atPath: root) {
                let head = Git.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root)
                let branch = head.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
                    ?? ""
                let isDefault = !branch.isEmpty && NewWorktree.base(in: root) == "origin/\(branch)"
                found.folders.append(.init(
                    path: root, branch: branch.isEmpty ? nil : branch, isDefaultBranch: isDefault,
                    isWorktree: GitSnapshot.isLinked(root)))
                // The default branch has no pull request of its own.
                guard !branch.isEmpty, !isDefault else { continue }
                found.branches.append((branch, root))
            }
            await self?.loadedBranches(pane, found)
        }
    }

    private func loadedBranches(_ pane: String, _ found: SessionBranches) {
        pullsLoading.remove(pane)
        defer { if pullsAgain.remove(pane) != nil { loadPulls(pane: pane, now: true) } }
        // A `/clear` since starts the list over without these.
        guard let agent = roster[pane], agent.sessionID == found.session else { return }
        sessionBranches[pane] = found
        for folder in found.folders { folders.note(folder, at: found.asked) }
        tellPlugins()
        takePulls(pane)
    }

    /// The app has come to the front or gone from it.
    func isInFront(_ isInFront: Bool) {
        feed.isInFront(isInFront)
    }

    /// The Mac has slept.
    func wokeUp() {
        feed.wokeUp()
    }

    /// The user wants to know how an agent's pull requests stand now.
    func checkPulls(pane: String) {
        guard checks.checking[pane] == nil, roster[pane] != nil else { return }
        checks.start(pane: pane, at: Date())
        loadPulls(pane: pane, now: true)
        Task {
            await refreshPulls(pane)
            checks.end(pane: pane)
        }
    }

    // MARK: What the plugins tell of pull requests

    /// The plugins that are on and have pull requests. What one that is off
    /// told would only grow old.
    func set(pullPlugins ids: Set<String>, commands: [[String]] = []) {
        publishCommands = commands
        guard ids != pullPlugins else { return }
        pullPlugins = ids
        for id in reports.keys where !ids.contains(id) { reports[id] = nil }
        checks.take(Array(reports.values))
    }

    /// Takes news of pull requests from a plugin.
    func take(_ update: PluginUpdate, from id: String, name: String) throws {
        let news = try PullRequestUpdate(update.content)
        if let opened = news.opened, !opened.isEmpty, let cause = update.cause,
            let command = commandTurns.last(where: { $0.event == cause })
        {
            pullWatch.opened(opened)
            change { $0.note(opened: opened, session: command.session, turn: command.turn, paneID: command.pane) }
        }
        if let report = news.report { take(report, from: id, name: name) }
    }

    private func take(_ report: PullRequestReport, from id: String, name: String) {
        let before = reports[id]?.report
        reports[id] = (name, report)
        checks.take(Array(reports.values))
        for (pane, known) in git {
            var facts = known
            takePull(&facts)
            show(facts, pane: pane)
        }
        // Most only say that nothing has changed since the last time.
        func said(_ report: PullRequestReport?) -> PullRequestReport? {
            guard var report else { return nil }
            func timeless(_ answer: PullRequestReport.Answer) -> PullRequestReport.Answer {
                var answer = answer
                (answer.asked, answer.checked) = (.distantPast, nil)
                return answer
            }
            report.pulls = report.pulls.mapValues(timeless)
            for index in report.branches.indices { report.branches[index].answer = report.branches[index].answer.map(timeless) }
            return report
        }
        if said(before) != said(report) { for agent in roster.agents { takePulls(agent.paneID) } }
        pullWatch.answered()
    }

    /// What was last told of a pull request.
    private func answer(of url: String) -> PullRequestReport.Answer? { reports.values.lazy.compactMap { $0.report.pulls[url] }.first }

    /// What was last told of a branch checked out in a folder. The one told to have a pull request, if several tell.
    private func answer(ofBranch name: String, in folder: String) -> PullRequestReport.Branch? {
        let found = reports.values.flatMap(\.report.branches).filter { $0.name == name && $0.folder == folder }
        return found.first { $0.answer?.pull != nil } ?? found.first { $0.answer != nil } ?? found.first
    }

    /// Whether there is no such pull request, or none for the user to see.
    private func isGone(_ url: String) -> Bool { answer(of: url).map { $0.trouble == nil && $0.pull == nil } ?? false }

    /// Puts what is known of the branch's pull request with the rest.
    private func takePull(_ facts: inout AgentGit) {
        guard let name = facts.branchName, let told = answer(ofBranch: name, in: facts.root) else { return }
        guard let answer = told.answer else {
            // It cannot be told any more which branch there is meant, such as without a remote.
            (facts.pull, facts.pullTrouble) = (nil, nil)
            return
        }
        switch answer.trouble?.kind {
        case nil: (facts.pull, facts.pullTrouble) = (answer.pull, nil)
        // What was not said is no change, but a note may say why.
        case .signedOut, .refused: facts.pullTrouble = answer.trouble
        case .limited, .unreachable, .other: break
        }
    }

    /// Goes through what is known of an agent's pull requests: the session's
    /// own, those of the branches it worked in, and those from before a `/clear`.
    private func takePulls(_ pane: String) {
        guard let agent = roster[pane], let known = sessionBranches[pane], known.session == agent.sessionID else { return }
        let listed = agent.listedPullRequests
        var found: [PullRequest] = []
        var branches: [String] = []
        var isPushed = false
        var signedOut: PullRequestReport.Trouble?
        var refusals: [PullRequestRefusal] = []
        // Whose pull requests are shown, in small letters.
        var owners: Set<String> = []
        // Whether something was left unsaid for a reason that passes.
        var isUnsure = false
        // A refusal is noted when the user would miss the pull request: that of `url`, or a branch's.
        func pull(_ answer: PullRequestReport.Answer?, url: String? = nil, isMissed: Bool) -> PullRequest? {
            guard let answer else {
                isUnsure = true
                return nil
            }
            guard let trouble = answer.trouble else {
                if answer.pull != nil, let owner = answer.owner { owners.insert(owner.lowercased()) }
                return answer.pull
            }
            switch trouble.kind {
            case .signedOut: signedOut = trouble
            case .refused:
                guard isMissed else { break }
                let missed = url.map { PullRequestRefusal.Missed(url: $0, owner: answer.owner, repository: answer.repository) }
                PullRequestRefusal.note(trouble, of: missed.map { [$0] } ?? [], in: &refusals)
            case .limited, .unreachable, .other: isUnsure = true
            }
            return nil
        }
        for branch in known.branches {
            if !branches.contains(branch.name) { branches.append(branch.name) }
            guard let told = answer(ofBranch: branch.name, in: branch.folder) else {
                isUnsure = true
                continue
            }
            if let answer = told.answer, let pull = pull(answer, isMissed: told.isPushed) {
                if !found.contains(where: { $0.url == pull.url }) { found.append(pull) }
            } else if told.isPushed {
                isPushed = true
            }
        }
        // One whose repository has moved is told of with another URL.
        var moved: [String: String] = [:]
        for url in agent.pullRequests where !found.contains(where: { $0.url == url }) {
            guard let pull = pull(answer(of: url), url: url, isMissed: listed.contains(url)) else { continue }
            if pull.url != url { moved[url] = pull.url }
            if !found.contains(where: { $0.url == pull.url }) { found.append(pull) }
        }
        // Apart from the rest: these are not the current session's.
        var before: [PullRequest] = []
        for url in agent.earlierPullRequests where !(found + before).contains(where: { $0.url == url }) {
            guard let pull = pull(answer(of: url), url: url, isMissed: true) else { continue }
            if pull.url != url { moved[url] = pull.url }
            if !(found + before).contains(where: { $0.url == pull.url }) { before.append(pull) }
        }
        loadedPulls(
            pane, session: known.session, found, earlier: before, moved: moved, branches: branches, isPushed: isPushed,
            signedOut: signedOut, refusals: refusals, owners: owners, isUnsure: isUnsure)
    }

    /// What was dismissed, as it was saved. A build from before the names were
    /// neutral saved it under another, which is read once and then gone.
    private static func dismissedTroubles(in defaults: UserDefaults?) -> Set<String> {
        guard let defaults else { return [] }
        for key in BundledPlugins.retiredDefaults { defaults.removeObject(forKey: key) }
        if let old = defaults.stringArray(forKey: BundledPlugins.formerDismissedTroublesKey) {
            if defaults.object(forKey: dismissedTroublesKey) == nil { defaults.set(old, forKey: dismissedTroublesKey) }
            defaults.removeObject(forKey: BundledPlugins.formerDismissedTroublesKey)
        }
        return Set(defaults.stringArray(forKey: dismissedTroublesKey) ?? [])
    }

    /// What the plugin says of the sign-in it lacks, when the want of it keeps
    /// an agent's pull requests from showing or from being kept current, and
    /// the user has not dismissed that.
    func signInNote(for agent: Agent) -> PullRequestReport.Trouble? {
        guard keepsPulls else { return nil }
        let hasListed = !(agent.listedPullRequests + agent.earlierPullRequests).isEmpty
        var trouble: PullRequestReport.Trouble?
        if let session = agent.sessionID, hasListed || pushedSessions.contains(session) { trouble = signedOutSessions[session] }
        if trouble == nil, let facts = git[agent.paneID], facts.pull != nil, facts.pullTrouble?.kind == .signedOut {
            trouble = facts.pullTrouble
        }
        guard let trouble, !dismissedSignInNotes.contains(trouble.message) else { return nil }
        return trouble
    }

    func dismissSignInNote(_ trouble: PullRequestReport.Trouble) { dismissedSignInNotes.insert(trouble.message) }

    /// Who keeps an agent's pull requests from showing or from being kept
    /// current, but for those the user has dismissed.
    func pullRefusals(for agent: Agent) -> [PullRequestRefusal] {
        guard keepsPulls else { return [] }
        let listed = agent.listedPullRequests + agent.earlierPullRequests
        var all = (agent.sessionID.flatMap { refusals[$0] } ?? []).compactMap { known -> PullRequestRefusal? in
            // One may have been removed from the list since.
            let missed = known.missed.filter { listed.contains($0.url) }
            return missed.isEmpty && !known.missed.isEmpty ? nil : PullRequestRefusal(trouble: known.trouble, missed: missed)
        }
        if let facts = git[agent.paneID], let pull = facts.pull, let trouble = facts.pullTrouble, trouble.kind == .refused {
            let answer = facts.branchName.flatMap { self.answer(ofBranch: $0, in: facts.root)?.answer }
            PullRequestRefusal.note(
                trouble, of: [.init(url: pull.url, owner: answer?.owner, repository: answer?.repository)], in: &all)
        }
        return all.filter { !dismissedTroubles.contains($0.trouble.message) }
    }

    func dismiss(_ refusal: PullRequestRefusal) { dismissedTroubles.insert(refusal.trouble.message) }

    private func loadedPulls(
        _ pane: String, session: String?, _ found: [PullRequest], earlier: [PullRequest], moved: [String: String],
        branches: [String], isPushed: Bool, signedOut: PullRequestReport.Trouble?, refusals refused: [PullRequestRefusal],
        owners: Set<String>, isUnsure: Bool
    ) {
        if let session, pushedSessions.contains(session) != isPushed {
            if isPushed { pushedSessions.insert(session) } else { pushedSessions.remove(session) }
        }
        if let session, signedOutSessions[session] != signedOut { signedOutSessions[session] = signedOut }
        // A session whose pane has moved on to another, or is gone, wants nothing any more.
        if !signedOutSessions.isEmpty {
            let live = Set(roster.agents.compactMap(\.sessionID))
            if signedOutSessions.keys.contains(where: { !live.contains($0) }) {
                signedOutSessions = signedOutSessions.filter { live.contains($0.key) }
            }
        }
        // The want of a sign-in has ended, so it is news if it comes back: also when it was
        // an earlier run that saw it. Only by pull requests that did load, with nothing left
        // unsaid and no session still wanting: where nothing is asked, nothing is wanting.
        if signedOut == nil, !isUnsure, !(found.isEmpty && earlier.isEmpty), signedOutSessions.isEmpty,
            !dismissedSignInNotes.isEmpty
        {
            dismissedSignInNotes = []
        }
        if let session {
            let before = refusals[session] ?? []
            // What was not said does not end a refusal.
            var now = isUnsure ? before : refused
            if isUnsure { for one in refused { PullRequestRefusal.note(one.trouble, of: one.missed, in: &now) } }
            if now != before { refusals[session] = now.isEmpty ? nil : now }
            // One that has ended is news if it comes back. Only by what the
            // organization now gives: it lets anyone see what is public.
            for trouble in before.map(\.trouble) where !now.contains(where: { $0.trouble == trouble }) {
                guard let owner = trouble.owner?.lowercased(), owners.contains(owner) else { continue }
                if dismissedTroubles.contains(trouble.message) { dismissedTroubles.remove(trouble.message) }
            }
        }
        for (old, new) in moved {
            // One moved before may have moved on, or back.
            movedPulls = movedPulls.mapValues { $0 == old ? new : $0 }
            movedPulls[old] = new
            pullWatch.moved(old, to: new)
        }
        let titles = Dictionary(found.filter { !$0.title.isEmpty }.map { ($0.url, $0.title) }) { $1 }
        change {
            // First, so that none is taken for one not listed before.
            $0.follow(movedPullRequests: moved)
            $0.note(pullRequests: found.map(\.url), paneID: pane)
            $0.note(branches: branches, pullRequestTitles: titles, paneID: pane)
        }
        if let session, let opened = roster[pane]?.openedPullRequests {
            tickets.look(inTitles: titles.filter { opened.contains($0.key) }, session: session, pane: pane)
        }
        for pull in found + earlier where pulls[pull.url] != pull { pulls[pull.url] = pull }
        let listed = Set(roster.agents.flatMap { $0.pullRequests + $0.earlierPullRequests + $0.clearedDone.pullRequests })
        // One that is gone stays with its session, and shows again if it is back.
        let shown = Set((found + earlier).map(\.url))
        for url in pulls.keys where !listed.contains(url) || (isGone(url) && !shown.contains(url)) { pulls[url] = nil }
    }

    private func loadedGit(_ pane: String, _ loaded: AgentGit?, at asked: Date) {
        gitLoading.remove(pane)
        let again = gitAgain.remove(pane) != nil
        guard roster[pane] != nil else { return }
        var loaded = loaded
        if var facts = loaded {
            takePull(&facts)
            loaded = facts
            folders.note(
                .init(
                    path: facts.root, branch: facts.branchName, isDefaultBranch: facts.isDefaultBranch,
                    isWorktree: facts.worktree != nil), at: asked)
        }
        show(loaded, pane: pane)
        tellPlugins()
        if again { loadGit(pane: pane, now: true, at: Date()) }
    }

    private func show(_ facts: AgentGit?, pane: String) {
        if git[pane] != facts {
            git[pane] = facts
            tellPlugins()
        }
    }

    /// Tells the plugins which agents there are, where they work and which tickets are on screen.
    private func tellPlugins() {
        let agents = roster.agents.map { agent in
            // The present one first.
            var paths = [git[agent.paneID]?.root].compactMap(\.self)
            if let known = sessionBranches[agent.paneID], known.session == agent.sessionID {
                paths += known.folders.map(\.path).filter { !paths.contains($0) }
            }
            let state: PluginContext.Agent.State =
                switch agent.state {
                case .idle: .idle
                case .working: .working
                case .blocked: .blocked
                case .done: .done
                }
            return PluginContext.Agent(
                id: agent.paneID, session: agent.sessionID, state: state, folders: paths.compactMap { folders[$0] },
                pulls: agent.pullRequests + agent.earlierPullRequests, awaitedPulls: pullWatch.awaited(in: agent.paneID))
        }
        folders.keep(only: Set(agents.flatMap(\.folders).map(\.path)))
        feed.update(agents: agents, tickets: tickets.forPlugins)
    }

    /// Answers a permission request from outside its pane.
    func answer(approval id: String, allow: Bool) {
        replies.removeValue(forKey: id)?.send(allow ? AgentReply.allow : AgentReply.deny)
        change { $0.resolve(approval: id) }
    }

    /// Hangs up on the hooks whose request is no longer open: it was
    /// answered in the pane, or the session moved on.
    private func dropAnsweredRequests() {
        let open = roster.approvals
        for id in replies.keys where !open.contains(id) {
            replies.removeValue(forKey: id)?.send(nil)
        }
    }

    /// The user has looked a turn over, or takes that back.
    func mark(turn: Int, reviewed: Bool, paneID: String) {
        change { $0.mark(turn: turn, reviewed: reviewed, paneID: paneID) }
    }

    /// The user's comments on a turn's lines, as they are now.
    func set(comments: [ReviewComment], turn: Int, paneID: String) {
        change { $0.set(comments: comments, turn: turn, paneID: paneID) }
    }

    /// The files of a turn's repository the user has reverted, as they are now.
    func set(reverted: [String], root: String, turn: Int, paneID: String) {
        change { $0.set(reverted: reverted, root: root, turn: turn, paneID: paneID) }
    }

    /// The user has looked over every turn of an agent's that waits for review.
    func markAllReviewed(paneID: String) {
        guard roster[paneID]?.toReview ?? 0 > 0 else { return }
        change { $0.markAllReviewed(paneID: paneID) }
    }

    /// The user has cleared what is done from the lists.
    func clearDone(_ work: SessionWork, paneID: String) {
        let titles = pulls.mapValues(\.title)
        change {
            $0.clearDone(
                pullRequests: Set(work.earlierPulls.map(\.id)), tickets: Set(work.earlierTickets.map(\.id)), titles: titles,
                paneID: paneID)
        }
    }

    /// The user takes that back.
    func undoClearingDone(paneID: String) {
        change { $0.undoClearingDone(paneID: paneID) }
        // Not asked for while they were off the list.
        loadPulls(pane: paneID, now: true)
    }

    /// The user says a pull request is not the session's, or not that of the
    /// sessions before a `/clear`.
    func remove(pullRequest url: String, earlier: Bool, paneID: String) {
        change { $0.remove(pullRequest: url, earlier: earlier, paneID: paneID) }
    }

    /// The user says that the session works on a ticket it had mentioned.
    func link(ticket id: AgentTicket.ID, paneID: String) {
        change { $0.link(ticket: id, paneID: paneID) }
    }

    /// The user says a ticket is not the session's, or not that of the
    /// sessions before a `/clear`.
    func remove(ticket id: AgentTicket.ID, earlier: Bool, paneID: String) {
        change { $0.remove(ticket: id, earlier: earlier, paneID: paneID) }
    }

    /// The user is looking at a pane.
    func seen(pane: String) {
        guard roster[pane]?.needsAttention == true else { return }
        change { $0.markSeen(paneID: pane) }
    }

    private func change(_ body: (inout AgentRoster) -> Void) {
        var changed = roster
        body(&changed)
        defer { dropAnsweredRequests() }
        guard changed != roster else { return }
        let calling = roster.attention
        if changed.knownWindows != roster.knownWindows {
            defaults?.set(changed.knownWindows, forKey: Self.windowsKey)
        }
        let before = roster
        roster = changed
        tellPlugins()
        noteTime()
        pullWatch.agentsChanged()
        for agent in changed.agents {
            if let session = agent.sessionID, restored[agent.paneID, default: []].insert(session).inserted {
                restore(session: session, pane: agent.paneID)
            }
            let was = before[agent.paneID]
            if agent.turns != was?.turns || agent.sessionPullRequests != was?.sessionPullRequests
                || agent.sessionTickets != was?.sessionTickets
                || agent.sessionDetails != was?.sessionDetails
            {
                scheduleSave(agent.paneID)
            }
            if agent.worktrees.last != was?.worktrees.last || agent.movedRepository != was?.movedRepository {
                if gitLoading.contains(agent.paneID) {
                    gitAgain.insert(agent.paneID)
                } else {
                    loadGit(pane: agent.paneID, now: true, at: Date())
                }
            }
        }
        for agent in before.agents where changed[agent.paneID] == nil { saveLast(of: agent, in: before) }
        for pane in lastDirectory.keys where changed[pane] == nil { lastDirectory[pane] = nil }
        for pane in lastWritten.keys where changed[pane] == nil { lastWritten[pane] = nil }
        for pane in restored.keys where changed[pane] == nil { restored[pane] = nil }
        for pane in git.keys where changed[pane] == nil {
            git[pane] = nil
            gitAsked[pane] = nil
        }
        for pane in pullsAsked.keys where changed[pane] == nil {
            pullsAsked[pane] = nil
            sessionBranches[pane] = nil
        }
        tellPlugins()
        for pane in snapshots.keys where changed[pane] == nil {
            snapshots[pane] = nil
            snapshotAsked[pane] = nil
            seenFolders[pane] = nil
            commands[pane] = nil
            catchUps.removeValue(forKey: pane)?.cancel()
        }
        if changed.attention != calling { onAttentionChange() }
        onChange()
    }

    func stop() {
        listener?.stop()
        listener = nil
        sweeping?.cancel()
        indexing?.cancel()
        saveNow(synchronously: true)
    }

    // MARK: Saved turns

    /// Gives a pane's agent the turns saved for a session it has come to.
    private func restore(session: String, pane: String) {
        guard let archive else { return }
        Self.archiveQueue.async { [weak self] in
            guard let saved = TurnArchive.load(sessionID: session, from: archive) else { return }
            Task { @MainActor in self?.restored(saved, pane: pane) }
        }
    }

    private func restored(_ saved: TurnArchive, pane: String) {
        change { $0.restore(saved, paneID: pane) }
        // Asked at the session's start, before its turns were back to tell
        // which branches it worked in.
        loadPulls(pane: pane, now: true)
        tickets.retry(pane: pane)
    }

    private func scheduleSave(_ pane: String) {
        guard archive != nil else { return }
        unsaved.insert(pane)
        guard saving == nil else { return }
        saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.saveNow()
        }
    }

    /// Every read and write of saved turns, in the order they were asked
    /// for: two writes of one session from detached tasks could land out of
    /// order, and an older copy of its turns replace the newer one.
    private nonisolated static let archiveQueue = DispatchQueue(label: "ttyrant.turn-archive", qos: .utility)

    /// Writes each changed agent's turns, one file per session: in the
    /// background, or before returning when the app is quitting.
    func saveNow(synchronously: Bool = false) {
        saving?.cancel()
        saving = nil
        if synchronously, let usage {
            noteTime(settling: true)
            usage.save()
        }
        guard let archive else { return }
        let agents = unsaved.compactMap { roster[$0] }
        unsaved = []
        guard !agents.isEmpty else { return }
        let archives = agents.flatMap(Self.archives)
        let moved = movedPulls
        let write: @Sendable () -> Void = {
            for saved in archives {
                do { try saved.save(in: archive) } catch { NSLog("Could not save the turns of \(saved.sessionID): \(error)") }
            }
            for agent in agents { Self.saveTurnless(of: agent, moved: moved, in: archive) }
        }
        if synchronously { Self.archiveQueue.sync(execute: write) } else { Self.archiveQueue.async(execute: write) }
    }

    /// Saves an agent that has just left the roster, and then what git still
    /// has to say of its last turn. Claude can be gone moments after a turn's
    /// end, or in the middle of one.
    private func saveLast(of agent: Agent, in before: AgentRoster) {
        let pane = agent.paneID
        let isUnsaved = unsaved.remove(pane) != nil
        guard let archive else { return }
        var left = before
        let running = agent.turns.last.flatMap { $0.isRunning ? $0.id : nil }
        if let running {
            left.apply(AgentEvent(paneID: pane, name: "Interrupt"))
            enqueueChanges(pane: pane, turn: running)
        }
        guard let last = left[pane] else { return }
        if isUnsaved || running != nil {
            let moved = movedPulls
            Self.archiveQueue.async { Self.saveMerged(last, moved: moved, in: archive) }
        }
        guard let queue = snapshots[pane], let looks = queue.latest else { return }
        queue.left = left
        Task { [weak self] in
            await looks.value
            guard let looked = queue.left?[pane] else { return }
            self?.saveChanges(of: looked, since: last, in: archive)
        }
    }

    /// Adds to the saved sessions what git said of them after `last` was
    /// saved. One may have been resumed since, and have new turns: those stay,
    /// in the file and in the agent that has it now.
    private func saveChanges(of looked: Agent, since last: Agent, in archive: URL) {
        for session in looked.sessions(changedSince: last) {
            Self.archiveQueue.async { [weak self] in
                guard let was = TurnArchive.load(sessionID: session, from: archive) else { return }
                var saved = was
                saved.note(changesOf: looked, since: last)
                if saved != was {
                    do { try saved.save(in: archive) } catch { NSLog("Could not save the turns of \(session): \(error)") }
                }
                // After the file, so that an agent given its turns from before has them by now.
                Task { @MainActor in
                    self?.change { $0.note(changesOf: looked, since: last, session: session) }
                }
            }
        }
    }

    /// An agent's turns by the session they were asked in.
    nonisolated static func archives(of agent: Agent) -> [TurnArchive] {
        let sessions = Dictionary(grouping: agent.turns.filter { $0.sessionID != nil }) { $0.sessionID! }
        return sessions.map { session, turns in
            let details = agent.sessionDetails[session]
            return TurnArchive(
                sessionID: session, transcriptPath: agent.transcripts[session], turns: turns,
                pullRequests: agent.sessionPullRequests[session], name: details?.name,
                branches: details.flatMap { $0.branches.isEmpty ? nil : $0.branches },
                pullRequestTitles: details.flatMap { $0.pullRequestTitles.isEmpty ? nil : $0.pullRequestTitles },
                openedPullRequests: details.flatMap { $0.openedPullRequests.isEmpty ? nil : $0.openedPullRequests },
                removedPullRequests: details.flatMap {
                    $0.removedPullRequests.isEmpty ? nil : $0.removedPullRequests.sorted()
                }, tickets: agent.sessionTickets[session],
                worktrees: details.flatMap { $0.worktrees.isEmpty ? nil : $0.worktrees })
        }
    }

    /// Saves all there is of an agent that is gone, added to what is in its
    /// sessions' files: one just resumed may not have its turns back yet.
    private nonisolated static func saveMerged(_ agent: Agent, moved: [String: String], in archive: URL) {
        for var saved in archives(of: agent) {
            let session = saved.sessionID
            if var was = TurnArchive.load(sessionID: session, from: archive) {
                was.follow(movedPullRequests: moved)
                was.merge(turnsOf: agent)
                was.merge(
                    details: agent.sessionDetails[session], pullRequests: agent.sessionPullRequests[session] ?? [],
                    tickets: agent.sessionTickets[session], transcriptPath: agent.transcripts[session])
                saved = was
            }
            do { try saved.save(in: archive) } catch { NSLog("Could not save the turns of \(session): \(error)") }
        }
        saveTurnless(of: agent, moved: moved, in: archive)
    }

    /// Saves what is known of an agent's sessions that have no turns, as
    /// when the user removed them. Added to what is in the file, never in
    /// place of it: a session just resumed may not have its turns back yet.
    /// Only a pull request that has moved gives up its old URL there.
    private nonisolated static func saveTurnless(of agent: Agent, moved: [String: String], in archive: URL) {
        let withTurns = Set(agent.turns.compactMap(\.sessionID))
        let known = Set(agent.sessionPullRequests.keys).union(agent.sessionDetails.keys).union(agent.sessionTickets.keys)
        for session in known.subtracting(withTurns) {
            let was = TurnArchive.load(sessionID: session, from: archive)
            var saved = was ?? TurnArchive(sessionID: session, transcriptPath: nil, turns: [])
            saved.follow(movedPullRequests: moved)
            saved.merge(
                details: agent.sessionDetails[session], pullRequests: agent.sessionPullRequests[session] ?? [],
                tickets: agent.sessionTickets[session], transcriptPath: agent.transcripts[session])
            guard saved != was else { continue }
            do { try saved.save(in: archive) } catch { NSLog("Could not save the session \(session): \(error)") }
        }
    }

    /// A saved session that Claude can still resume.
    struct PastSession: Sendable {
        var id: String
        var transcript: String
        /// Empty when it has none.
        var name: String
        var ended: Date?
        var record: SessionRecord
        /// When each of its turns began, by the turn's number.
        var turnStarts: [Int: Date]
    }

    /// The names read from the transcripts of sessions saved without one;
    /// an empty one has none.
    @ObservationIgnored private var transcriptNames: [String: String] = [:]

    /// The sessions with saved turns, the latest first, read off the main
    /// thread. Those a pane's agent holds are among them.
    func pastSessions() async -> [PastSession] {
        guard let archive else { return [] }
        // On the queue of the saves, so none is read half way through them.
        let all = await withCheckedContinuation { done in
            Self.archiveQueue.async { done.resume(returning: TurnArchive.all(in: archive)) }
        }
        let known = transcriptNames
        // Side by side: reading a name goes through the end of a transcript.
        let sessions = await withTaskGroup(of: (Int, PastSession?).self) { group in
            for (index, saved) in all.enumerated() {
                group.addTask(priority: .userInitiated) { (index, Self.pastSession(saved, name: known[saved.sessionID])) }
            }
            var found = [PastSession?](repeating: nil, count: all.count)
            for await (index, session) in group { found[index] = session }
            return found.compactMap { $0 }
        }
        for session in sessions { transcriptNames[session.id] = session.name }
        return sessions
    }

    /// A saved session by its id; nil when Claude can't resume it.
    func pastSession(id: String) async -> PastSession? {
        guard let archive else { return nil }
        let name = transcriptNames[id]
        return await withCheckedContinuation { done in
            Self.archiveQueue.async {
                let saved = TurnArchive.load(sessionID: id, from: archive)
                done.resume(returning: saved.flatMap { Self.pastSession($0, name: name) })
            }
        }
    }

    /// A saved session as the search lists it; nil when Claude can't resume it.
    private nonisolated static func pastSession(_ saved: TurnArchive, name: String?) -> PastSession? {
        guard UUID(uuidString: saved.sessionID) != nil, let transcript = saved.transcriptPath,
            FileManager.default.fileExists(atPath: transcript)
        else { return nil }
        var saved = saved
        let name = saved.name ?? name ?? TranscriptUsage(path: transcript)?.sessionName ?? ""
        saved.name = name.isEmpty ? nil : name
        let last = saved.turns.last
        // With its turns removed, the transcript says when it was last at work.
        let written = last == nil ? try? FileManager.default.attributesOfItem(atPath: transcript)[.modificationDate] as? Date : nil
        return PastSession(
            id: saved.sessionID, transcript: transcript, name: name, ended: last?.ended ?? last?.started ?? written,
            record: SessionRecord(saved),
            turnStarts: Dictionary(saved.turns.map { ($0.id, $0.started) }) { _, last in last })
    }

    /// Deletes saved turns whose transcript Claude has deleted and old
    /// dropped images, and trims the restore log, at once and then once a day.
    private func startSweeping() {
        guard let archive, sweeping == nil else { return }
        sweeping = Task.detached(priority: .background) {
            while !Task.isCancelled {
                let removed = TurnArchive.sweep(in: archive)
                if !removed.isEmpty { ShellIntegration.standard.log("turns swept count=\(removed.count)") }
                let images = DroppedImages.sweep()
                if !images.isEmpty { ShellIntegration.standard.log("dropped images swept count=\(images.count)") }
                ShellIntegration.standard.trimRestoreLog()
                try? await Task.sleep(for: .seconds(24 * 3600))
            }
        }
    }

    // MARK: Usage by day

    /// How long after one look at the transcripts the next one starts.
    private static let indexInterval: Duration = .seconds(300)

    /// Adds what the transcripts have gained to the index of usage, at once
    /// and then every few minutes.
    private func startIndexing() {
        guard let usage, indexing == nil else { return }
        indexing = Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                await self?.noteTime(settling: true)
                usage.refresh()
                try? await Task.sleep(for: Self.indexInterval)
            }
        }
    }

    /// Adds up the time of the sessions whose state has changed, or of every
    /// session when `settling`.
    private func noteTime(settling: Bool = false) {
        guard let usage else { return }
        for span in clock.read(roster.agents, settling: settling) { usage.add(span) }
    }

    /// Marks a saved turn reviewed when no agent holds it any longer, as
    /// from a review tab opened again after its agent is gone.
    func markSaved(session: String, turn started: Date, reviewed: Bool) {
        guard let archive else { return }
        Self.archiveQueue.async {
            guard var saved = TurnArchive.load(sessionID: session, from: archive),
                let index = saved.index(ofTurnStarted: started)
            else { return }
            saved.turns[index].reviewed = reviewed
            try? saved.save(in: archive)
        }
    }

    /// Saves a turn's comments when no agent holds it any longer.
    func saveComments(_ comments: [ReviewComment], session: String, turn started: Date) {
        guard let archive else { return }
        Self.archiveQueue.async {
            guard var saved = TurnArchive.load(sessionID: session, from: archive),
                let index = saved.index(ofTurnStarted: started)
            else { return }
            saved.turns[index].comments = comments.isEmpty ? nil : comments
            try? saved.save(in: archive)
        }
    }

    /// Saves which files of a turn's repository are reverted when no agent
    /// holds the turn any longer.
    func saveReverted(_ reverted: [String], root: String, session: String, turn started: Date) {
        guard let archive else { return }
        Self.archiveQueue.async {
            guard var saved = TurnArchive.load(sessionID: session, from: archive),
                let index = saved.index(ofTurnStarted: started),
                let part = saved.turns[index].snapshots.firstIndex(where: { $0.root == root })
            else { return }
            saved.turns[index].snapshots[part].reverted = reverted.isEmpty ? nil : reverted
            try? saved.save(in: archive)
        }
    }

    /// Removes a turn from its agent and from where it is saved. A review
    /// tab open on it closes, as it watches `removedTurns`.
    func remove(turn id: Int, paneID: String) {
        var removed: Agent.Turn?
        change { removed = $0.remove(turn: id, paneID: paneID) }
        guard let removed else { return }
        forgetSaved([(paneID, removed)])
    }

    /// Removes every finished turn of the agent in `paneID`, or of every
    /// agent when it is nil, from the agents and from where they are saved.
    /// Running turns stay. Gives how many were removed.
    @discardableResult
    func removeFinishedTurns(paneID: String? = nil) -> Int {
        var removed: [(paneID: String, turn: Agent.Turn)] = []
        change { removed = $0.removeFinishedTurns(paneID: paneID) }
        forgetSaved(removed)
        return removed.count
    }

    /// Brings back the finished turns cleared last from the agent in
    /// `paneID`, and saves them with their sessions again.
    func undoClearingTurns(paneID: String) {
        var back: [Agent.Turn] = []
        change { back = $0.undoClearingTurns(paneID: paneID) }
        for turn in back {
            removedTurns.remove(RemovedTurn(pane: paneID, session: turn.sessionID, started: turn.started))
        }
    }

    /// Notes turns the user removed, and takes them out of their sessions'
    /// files. A session left with none keeps its name, branches and pull
    /// requests, so it can still be found and resumed.
    private func forgetSaved(_ removed: [(paneID: String, turn: Agent.Turn)]) {
        for (pane, turn) in removed {
            removedTurns.insert(RemovedTurn(pane: pane, session: turn.sessionID, started: turn.started))
        }
        guard let archive else { return }
        let bySession = Dictionary(grouping: removed.compactMap { item in
            item.turn.sessionID.map { (session: $0, started: item.turn.started) }
        }) { $0.session }
        guard !bySession.isEmpty else { return }
        Self.archiveQueue.async {
            for (session, turns) in bySession {
                guard var saved = TurnArchive.load(sessionID: session, from: archive),
                    saved.removeTurns(started: turns.map(\.started)) > 0
                else { continue }
                try? saved.save(in: archive)
            }
        }
    }

    /// The pane's shell is back at a prompt, so no Claude runs in it.
    func forget(pane: PaneID) {
        let name = pane.rawValue.uuidString
        if let agent = roster[name] {
            // Worth a line: an agent dropped while its Claude still runs is a bug.
            ShellIntegration.standard.log("agent dropped pane=\(name) state=\(agent.state.rawValue)")
        }
        change { $0.remove(paneID: name) }
    }
}

