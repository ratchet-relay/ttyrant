import Darwin
import Foundation

/// A terminal that is open in the app.
public struct ProcessTerminal: Hashable, Sendable {
    public var paneID: String
    /// Its shell; nil while none runs.
    public var shell: pid_t?
    /// The Claude session in it now.
    public var sessionID: String?
    /// The sessions it had before a `/clear`.
    public var earlierSessions: Set<String>
    /// Whether its shell runs something. That can be a program that is not
    /// listed: `sudo` and `top` run as root.
    public var isBusy: Bool

    public init(
        paneID: String, shell: pid_t?, sessionID: String? = nil, earlierSessions: Set<String> = [], isBusy: Bool = false
    ) {
        self.paneID = paneID
        self.shell = shell
        self.sessionID = sessionID
        self.earlierSessions = earlierSessions
        self.isBusy = isBusy
    }
}

/// A process with those it started that have the same owner.
public struct ProcessNode: Hashable, Sendable, Identifiable {
    public var process: RunningProcess
    public var children: [ProcessNode]
    public var id: ProcessIdentity { process.id }
}

/// The processes of one owner.
public struct ProcessGroup: Hashable, Sendable, Identifiable {
    public enum Owner: Hashable, Sendable {
        /// An open terminal, by its pane, with the Claude session in it now if there is one.
        case terminal(String)
        /// A Claude session that is in no open terminal any more, by its id.
        case endedSession(String)
        /// A terminal that is closed, by its pane.
        case closedTerminal(String)
        /// An app that was opened from a terminal, by its bundle's id. It is
        /// its own, and not a part of what opened it.
        case app(String)
        /// The terminals with only a shell that waits, all in one.
        case idleTerminals
    }

    public var id: Owner
    public var roots: [ProcessNode]
    public var cpu: Double?
    public var memory: UInt64
    public var count: Int

    /// Sorts processes under what started them: the terminals in their order,
    /// then what is left running, the apps, and the idle terminals. Those
    /// that no terminal of this app started are left out.
    /// - Parameters:
    ///   - app: this app's own process, whose terminals these are.
    ///   - root: this app's folder, which its terminals' processes name.
    public static func groups(
        of processes: [RunningProcess], terminals: [ProcessTerminal], app: pid_t = getpid(),
        root: String = ShellIntegration.standard.root.path
    ) -> [ProcessGroup] {
        let sorter = OwnerSorter(processes, terminals: terminals, app: app, root: root)
        var members: [Owner: [RunningProcess]] = [:]
        for process in processes {
            if let owner = sorter.owner(of: process) { members[owner, default: []].append(process) }
        }
        for terminal in terminals where terminal.sessionID == nil && !terminal.isBusy {
            let owner = Owner.terminal(terminal.paneID)
            guard let only = members[owner], only.count == 1, only[0].pid == terminal.shell else { continue }
            members[owner] = nil
            members[.idleTerminals, default: []] += only
        }
        let started = members.mapValues { $0.map(\.id.started).min() ?? .distantPast }
        func place(_ owner: Owner) -> Int {
            switch owner {
            case .terminal: 0
            case .endedSession, .closedTerminal: 1
            case .app: 2
            case .idleTerminals: 3
            }
        }
        let open = terminals.map { Owner.terminal($0.paneID) }
        let others = members.keys.filter { place($0) > 0 }.sorted { (place($0), started[$1]!) < (place($1), started[$0]!) }
        return (open + others).compactMap { owner in members[owner].map { ProcessGroup(id: owner, processes: $0) } }
    }

    init(id: Owner, processes: [RunningProcess]) {
        self.id = id
        let pids = Set(processes.map(\.pid))
        let children = Dictionary(grouping: processes.filter { pids.contains($0.parent) }, by: \.parent)
        func node(_ process: RunningProcess) -> ProcessNode {
            ProcessNode(process: process, children: (children[process.pid] ?? []).sorted { $0.pid < $1.pid }.map(node))
        }
        roots = processes.filter { !pids.contains($0.parent) }.sorted { $0.pid < $1.pid }.map(node)
        let known = processes.compactMap(\.cpu)
        cpu = known.isEmpty ? nil : known.reduce(0, +)
        memory = processes.reduce(0) { $0 + $1.memory }
        count = processes.count
    }
}

/// Finds whose each process is.
private final class OwnerSorter {
    typealias Owner = ProcessGroup.Owner
    private let byPID: [pid_t: RunningProcess]
    private let app: pid_t
    private let shells: [pid_t: String]
    private let panes: Set<String>
    private let paneOfSession: [String: String]
    private let earlierSessions: Set<String>
    /// The terminals where a Claude runs that has not said which session it is.
    private var silentPanes: Set<String> = []
    private var owners: [pid_t: Owner?] = [:]
    private var latestSessions: [pid_t: String] = [:]
    private let root: String
    /// Whether Docker was opened from a terminal of this app. launchd starts
    /// its machine, which says nothing of that itself.
    private let openedDocker: Bool

    init(_ processes: [RunningProcess], terminals: [ProcessTerminal], app: pid_t, root: String) {
        self.root = root
        openedDocker = processes.contains {
            $0.parent == 1 && $0.origin?.root == root && $0.origin?.bundleID == ProcessOrigin.docker
        }
        byPID = Dictionary(processes.map { ($0.pid, $0) }) { $1 }
        self.app = app
        shells = Dictionary(terminals.compactMap { terminal in terminal.shell.map { ($0, terminal.paneID) } }) { $1 }
        panes = Set(terminals.map(\.paneID))
        paneOfSession = Dictionary(terminals.compactMap { terminal in terminal.sessionID.map { ($0, terminal.paneID) } }) { $1 }
        earlierSessions = terminals.reduce(into: []) { $0.formUnion($1.earlierSessions) }
        let unnamed = Set(terminals.filter { $0.sessionID == nil }.map(\.paneID))
        for process in processes where process.name == "claude" {
            if case .terminal(let pane) = owner(of: process), unnamed.contains(pane) { silentPanes.insert(pane) }
        }
        // Found before it was known which terminals are silent.
        owners = [:]
    }

    func owner(of process: RunningProcess) -> Owner? {
        if let known = owners[process.pid] { return known }
        // Held while its parents are asked, so that a circle of them ends.
        owners[process.pid] = .some(nil)
        let owner = find(process)
        owners[process.pid] = .some(owner)
        return owner
    }

    private func find(_ process: RunningProcess) -> Owner? {
        guard process.pid != app else { return nil }
        if process.isDockerMachine { return openedDocker ? .app(ProcessOrigin.docker) : nil }
        if let pane = shells[process.pid] { return .terminal(pane) }
        let above = process.parent > 1 && process.parent != app ? byPID[process.parent].flatMap(owner(of:)) : nil
        if case .app = above { return above }
        guard let origin = process.origin else { return above }
        // Another TTYrant's, such as the installed app's in a development build.
        guard origin.root == root else { return origin.root == nil ? above : nil }
        if process.parent == 1, let bundle = origin.bundleID, !bundle.hasPrefix(Self.ownBundle) { return .app(bundle) }
        if let session = origin.sessionID {
            if let pane = paneOfSession[session] { return .terminal(pane) }
            if earlierSessions.contains(session) { return .endedSession(session) }
            // Not known, so not taken for ended while what started it still
            // runs: a `claude -p` in a session has one of its own, and tells nobody.
            if let above { return above }
            if let claude = nestedClaude(of: process, origin) { return owner(of: claude) ?? .endedSession(session) }
            if let pane = origin.paneID, silentPanes.contains(pane) { return .terminal(pane) }
            return .endedSession(session)
        }
        if let above { return above }
        guard let pane = origin.paneID else { return nil }
        return panes.contains(pane) ? .terminal(pane) : .closedTerminal(pane)
    }

    /// The Claude that started a process, while it runs, was itself started
    /// by another session, and is not known to have gone on to the next one.
    /// Its `/clear` is not reported: it shows only once the new session has a
    /// process running. Until then it keeps what the last one left.
    private func nestedClaude(of process: RunningProcess, _ origin: ProcessOrigin) -> RunningProcess? {
        guard let claude = origin.claude.flatMap({ byPID[$0] }), let outer = claude.origin?.sessionID, outer != origin.sessionID,
            // One that started later was only given the same number.
            claude.id.started <= process.id.started, latestSession(of: claude) == origin.sessionID
        else { return nil }
        return claude
    }

    /// The session of a Claude that began last, by the first of its processes
    /// that still run. Not by the last one: what an earlier session left can
    /// start more at any time.
    private func latestSession(of claude: RunningProcess) -> String? {
        if let known = latestSessions[claude.pid] { return known }
        var began: [String: Date] = [:]
        for process in byPID.values where process.origin?.claude == claude.pid && process.id.started >= claude.id.started {
            guard let session = process.origin?.sessionID else { continue }
            began[session] = min(began[session] ?? .distantFuture, process.id.started)
        }
        let latest = began.max { $0.value < $1.value }?.key
        latestSessions[claude.pid] = latest
        return latest
    }

    /// What the ids of every build of the app start with.
    private static let ownBundle = "com.ttyrant."
}
