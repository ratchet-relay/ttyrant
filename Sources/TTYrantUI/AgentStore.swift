import Foundation
import Observation
import TTYrantKit

/// Where an agent's directory stands in git.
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

/// The app's agents: every pane's Claude session, in every window, as the
/// hooks report it.
@MainActor
@Observable
final class AgentStore {
    private(set) var roster = AgentRoster()
    /// Where the models' context windows are kept between runs.
    @ObservationIgnored private let defaults: UserDefaults?
    private static let windowsKey = "agentContextWindows"

    /// `defaults` remembers each model's context window; none in tests.
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        roster.knownWindows = (defaults?.dictionary(forKey: Self.windowsKey) as? [String: Int]) ?? [:]
    }
    /// Git's view of each agent's directory, by pane id; none outside a repository.
    private(set) var git: [String: AgentGit] = [:]
    @ObservationIgnored private var gitAsked: [String: Date] = [:]
    @ObservationIgnored private var pullAsked: [String: Date] = [:]
    @ObservationIgnored private var gitLoading: Set<String> = []
    @ObservationIgnored private var usageAsked: [String: Date] = [:]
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

    /// Starts taking the hooks' reports. Without the socket the panes still
    /// work; the agent list only stays empty.
    func start(socket: URL) {
        do {
            listener = try AgentListener(path: socket.path) { [weak self] event, reply in
                Task { @MainActor in
                    guard let self else { return }
                    self.apply(event, reply: reply)
                }
            }
        } catch {
            NSLog("Could not listen for Claude's hooks at \(socket.path): \(error)")
        }
    }

    /// Every window's panes in order; the agents follow it.
    func setPaneOrder(_ order: [String]) {
        change { $0.paneOrder = order }
    }

    func apply(_ event: AgentEvent, reply: AgentReply? = nil, at date: Date = Date()) {
        if let id = event.requestID, let reply { replies[id] = reply }
        if event.name == "SessionStart" {
            ShellIntegration.standard.log(
                "agent start pane=\(event.paneID) source=\(event.reason ?? "none") model=\(event.model ?? "none") "
                    + "tokens=\(event.contextTokens.map(String.init) ?? "none")")
        }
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
        // Git and the transcript are asked at the ends of a turn, and now
        // and then during one.
        let ends = ["SessionStart", "Stop", "StopFailure", "Interrupt"].contains(event.name)
        loadUsage(pane: event.paneID, now: ends, at: date)
        loadGit(pane: event.paneID, now: ends, at: date)
    }

    /// Reads the transcript for the model and how full the context is, which
    /// the hooks do not say. By itself, not behind git: a large repository
    /// takes git a while, and a resumed session has nothing else to show.
    private func loadUsage(pane: String, now: Bool, at date: Date) {
        guard let transcript = roster[pane]?.transcriptPath else { return }
        if !now, let asked = usageAsked[pane], date.timeIntervalSince(asked) < 15 { return }
        usageAsked[pane] = date
        Task.detached(priority: .utility) { [weak self] in
            guard let usage = TranscriptUsage(path: transcript) else { return }
            await self?.loadedUsage(pane, usage)
        }
    }

    private func loadedUsage(_ pane: String, _ usage: TranscriptUsage) {
        change { $0.note(usage, paneID: pane) }
    }

    private func loadGit(pane: String, now: Bool, at date: Date) {
        guard let directory = roster[pane]?.directory else {
            git[pane] = nil
            return
        }
        if !now, let asked = gitAsked[pane], date.timeIntervalSince(asked) < 15 { return }
        guard !gitLoading.contains(pane) else { return }
        gitAsked[pane] = date
        gitLoading.insert(pane)
        // The pull request is asked of GitHub, so less often: when a turn
        // ends, which is when one tends to have been opened, and otherwise
        // once a minute.
        let askPull = now || pullAsked[pane].map { date.timeIntervalSince($0) >= 60 } ?? true
        if askPull { pullAsked[pane] = date }
        let known = git[pane]
        Task.detached(priority: .utility) { [weak self] in
            var loaded = GitStatus.load(directory: directory).map(AgentGit.init)
            if let facts = loaded {
                loaded?.progress = BranchProgress.load(in: facts.root)
                // The default branch has no pull request of its own.
                if let branch = facts.branchName, askPull, NewWorktree.base(in: facts.root) != "origin/\(branch)" {
                    loaded?.pull = PullRequest.find(branch: branch, in: facts.root)
                } else if known?.branchName == facts.branchName, known?.root == facts.root {
                    loaded?.pull = known?.pull
                }
            }
            await self?.loadedGit(pane, loaded)
        }
    }

    private func loadedGit(_ pane: String, _ loaded: AgentGit?) {
        gitLoading.remove(pane)
        guard roster[pane] != nil else { return }
        if git[pane] != loaded { git[pane] = loaded }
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
        let calling = roster.needingAttention
        if changed.knownWindows != roster.knownWindows {
            defaults?.set(changed.knownWindows, forKey: Self.windowsKey)
        }
        roster = changed
        for pane in git.keys where changed[pane] == nil {
            git[pane] = nil
            gitAsked[pane] = nil
            pullAsked[pane] = nil
        }
        if changed.needingAttention != calling { onAttentionChange() }
        onChange()
    }

    func stop() {
        listener?.stop()
        listener = nil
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

    /// Drops the agents of panes that are gone.
    func keep(only panes: Set<PaneID>) {
        let live = Set(panes.map(\.rawValue.uuidString))
        change { roster in
            for agent in roster.agents where !live.contains(agent.paneID) {
                roster.remove(paneID: agent.paneID)
            }
        }
    }
}
