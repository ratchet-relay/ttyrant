import AppKit
import Observation
import TTYrantKit

/// An open terminal as the Task Manager lists it.
struct ListedTerminal: Equatable {
    var terminal: ProcessTerminal
    /// The session's name, or what the shell is at.
    var title: String
}

/// Reads the processes off the main thread, one time after another.
private actor ProcessReader {
    // Made here and never given out.
    private let sampler = ProcessSampler()
    func sample() -> [RunningProcess] { sampler.sample() }
}

/// What the Task Manager shows. It reads the processes only while the
/// window can be seen.
@MainActor
@Observable
final class TaskManagerModel {
    private(set) var groups: [ProcessGroup] = []
    /// The names of sessions that are in no terminal any more, by id; an
    /// empty one was looked for and not found.
    private(set) var endedNames: [String: String] = [:]
    private var titles: [String: String] = [:]
    private var sessions: [String: String] = [:]
    /// The terminal of each shell, by the shell's process.
    private var shells: [pid_t: String] = [:]

    @ObservationIgnored private var root = ""
    @ObservationIgnored private let reader = ProcessReader()
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private let terminals: () -> [ListedTerminal]
    @ObservationIgnored private let sessionName: (String) async -> String?
    /// Called once new processes were read.
    @ObservationIgnored var onChange: () -> Void = {}

    static let interval = Duration.seconds(2)
    /// CPU is known from the second time on, so that one comes soon.
    static let firstInterval = Duration.milliseconds(500)

    init(terminals: @escaping () -> [ListedTerminal], sessionName: @escaping (String) async -> String?) {
        self.terminals = terminals
        self.sessionName = sessionName
    }

    var isWatching: Bool { watching != nil }

    func watch(_ watches: Bool) {
        guard watches != isWatching else { return }
        watching?.cancel()
        watching = nil
        guard watches else { return }
        watching = Task { [weak self] in
            var wait = Self.firstInterval
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: wait)
                wait = Self.interval
            }
        }
    }

    func refresh() async {
        let processes = await reader.sample()
        guard !Task.isCancelled else { return }
        let listed = terminals()
        show(processes, listed)
        await findNames()
        guard !Task.isCancelled else { return }
        onChange()
    }

    /// Looks up the names of the sessions that are in no terminal, once each.
    func findNames() async {
        let needed = groups.compactMap { group -> String? in
            if case .endedSession(let id) = group.id { return id }
            return opener(of: group)?.sessionID
        }
        for id in needed where endedNames[id] == nil && !sessions.values.contains(id) {
            endedNames[id] = await sessionName(id) ?? ""
        }
    }

    func show(_ processes: [RunningProcess], _ listed: [ListedTerminal], app: pid_t = getpid(), root: String = ShellIntegration.standard.root.path) {
        titles = Dictionary(listed.map { ($0.terminal.paneID, $0.title) }) { $1 }
        sessions = Dictionary(listed.compactMap { one in one.terminal.sessionID.map { (one.terminal.paneID, $0) } }) { $1 }
        self.root = root
        shells = Dictionary(listed.compactMap { one in one.terminal.shell.map { ($0, one.terminal.paneID) } }) { $1 }
        // Claude's first, each kind in the order of the tabs.
        let agents = listed.filter { $0.terminal.sessionID != nil }, others = listed.filter { $0.terminal.sessionID == nil }
        groups = ProcessGroup.groups(of: processes, terminals: (agents + others).map(\.terminal), app: app, root: root)
    }

    // MARK: What is said of them

    func title(of owner: ProcessGroup.Owner) -> String {
        switch owner {
        case .terminal(let pane): titles[pane] ?? "Terminal"
        case .endedSession(let id): name(ofSession: id)
        case .closedTerminal: "From a closed terminal"
        case .app(ProcessOrigin.docker): "Docker"
        case .app(let id): Self.appName(id)
        case .idleTerminals: "Idle terminals"
        }
    }

    /// What kind of thing a group is, before its title.
    func kind(of owner: ProcessGroup.Owner) -> String {
        switch owner {
        case .terminal(let pane): sessions[pane] == nil ? "Terminal" : "Claude"
        case .endedSession, .closedTerminal: "Left running"
        case .app: "App"
        case .idleTerminals: ""
        }
    }

    func icon(of owner: ProcessGroup.Owner) -> NSImage {
        switch owner {
        case .terminal(let pane): sessions[pane] == nil ? Self.tile(.terminal, .blue) : Self.tile(.sparkle, .orange)
        case .endedSession, .closedTerminal: Self.tile(.clock, .red)
        case .app(let id): Self.appIcon(id) ?? Self.tile(.cube, .blue)
        case .idleTerminals: Self.tile(.terminal, .gray)
        }
    }

    private static let shellNames: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu"]

    /// What kind of process it is, before its name.
    static func kind(of process: RunningProcess, in owner: ProcessGroup.Owner) -> String {
        if process.isDockerMachine { return "Virtual machine" }
        if owner == .idleTerminals || shellNames.contains(process.name) { return "Shell" }
        if case .app = owner { return "Process" }
        return process.name == "claude" ? "" : "Command"
    }

    /// What it is, after its title.
    func note(on group: ProcessGroup) -> String {
        switch group.id {
        case .terminal: ""
        case .endedSession: "Its Claude session ended, this did not"
        case .closedTerminal: "Its terminal was closed, this was not"
        case .app:
            opener(of: group)?.sessionID.map { "Opened by Claude in “\(name(ofSession: $0))”" } ?? "Opened from a terminal"
        case .idleTerminals: "Only a shell, waiting for a command"
        }
    }

    /// What a process is called in the list.
    func name(of process: RunningProcess, in owner: ProcessGroup.Owner) -> String {
        if process.isDockerMachine { return "all containers" }
        if owner == .idleTerminals, let title = shells[process.pid].flatMap({ titles[$0] }) { return title }
        if process.name == "claude" { return "Claude Code" }
        return process.script.map { "\(process.name) \($0)" } ?? process.name
    }

    /// Who opened an app from one of this app's terminals.
    func opener(of group: ProcessGroup) -> ProcessOrigin? {
        guard case .app = group.id else { return nil }
        return group.roots.lazy.compactMap(\.process.origin).first { $0.root == self.root && ($0.sessionID ?? $0.paneID) != nil }
    }

    /// What there is to know of a group, in a sentence or two.
    func details(of group: ProcessGroup) -> String {
        guard case .app(let id) = group.id else {
            let note = note(on: group)
            return note.isEmpty ? (sessionID(of: group.id) == nil ? "A terminal and what runs in it." : "A Claude session and what it runs.") : note + "."
        }
        let when = group.roots.filter { !$0.process.isDockerMachine }.map(\.process.id.started).min()
            .map { ", " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        let shared = id == ProcessOrigin.docker
            ? "\nIt has every container on this Mac, also those that others started." : ""
        return note(on: group) + when + "." + shared
    }

    private static var icons: [String: NSImage] = [:]
    static let iconSize: CGFloat = 18

    /// A white icon on a colored tile, as the panels have for a workspace.
    private static func tile(_ icon: Icon, _ color: WorkspaceColor) -> NSImage {
        let key = "\(icon.rawValue) \(color)"
        if let known = icons[key] { return known }
        let fill = color.nsColor, mark = icon.image(size: 12, color: .white)
        let image = NSImage(size: NSSize(width: iconSize, height: iconSize), flipped: false) { rect in
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: iconSize * 0.26, yRadius: iconSize * 0.26).fill()
            mark.draw(in: rect.insetBy(dx: 3, dy: 3))
            return true
        }
        icons[key] = image
        return image
    }

    private static func appIcon(_ id: String) -> NSImage? {
        if let known = icons[id] { return known }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        let image = NSImage(size: NSSize(width: iconSize, height: iconSize), flipped: false) { rect in
            icon.draw(in: rect)
            return true
        }
        icons[id] = image
        return image
    }

    /// Kept: macOS is slow to say, and it is asked for at every update.
    private static var appNames: [String: String] = [:]

    private static func appName(_ id: String) -> String {
        if let known = appNames[id] { return known }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? id
        appNames[id] = name
        return name
    }

    /// The session's name, or the start of its id when it has none.
    func name(ofSession id: String) -> String {
        if let pane = sessions.first(where: { $0.value == id })?.key, let title = titles[pane] { return title }
        if let name = endedNames[id], !name.isEmpty { return name }
        return "Session \(id.prefix(8))"
    }

    /// The open terminal that a row is in. The idle ones share a group, so
    /// there the shell tells which it is.
    func pane(of owner: ProcessGroup.Owner, _ process: RunningProcess?) -> String? {
        switch owner {
        case .terminal(let pane): pane
        case .idleTerminals: process.flatMap { shells[$0.pid] }
        case .endedSession, .closedTerminal, .app: nil
        }
    }

    func sessionID(of owner: ProcessGroup.Owner) -> String? {
        switch owner {
        case .terminal(let pane): sessions[pane]
        case .endedSession(let id): id
        case .closedTerminal, .app, .idleTerminals: nil
        }
    }

    // MARK: Stopping

    /// Whether everything in a group can be stopped at once: only what was
    /// left running. An open terminal is closed as a terminal.
    static func canStopAll(_ owner: ProcessGroup.Owner) -> Bool {
        switch owner {
        case .endedSession, .closedTerminal: true
        case .terminal, .app, .idleTerminals: false
        }
    }

    /// Whether a process can be stopped from here. Not Docker's machine:
    /// every container would go with it.
    static func canStop(_ process: RunningProcess) -> Bool { !process.isDockerMachine }

    /// Asks them to end, or ends them. One that ended meanwhile is left
    /// alone, also when another process has its number by now.
    static func stop(_ processes: [ProcessIdentity], force: Bool) {
        for process in processes { process.signal(force ? SIGKILL : SIGTERM) }
    }
}
