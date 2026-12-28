import Foundation
import os
import PluginKit

/// Where the host keeps what belongs to plugins.
public struct PluginFolders: Sendable {
    public var root: URL

    public init(root: URL) {
        self.root = root
    }

    func data(_ id: String) -> URL { root.appendingPathComponent("data/\(id)") }
    func log(_ id: String) -> URL { root.appendingPathComponent("logs/\(id).log") }
    /// The plugins the user installed, each in a folder named by its id.
    public var installed: URL { root.appendingPathComponent("installed", isDirectory: true) }
    /// What is wrong with the plugins that cannot be installed or used.
    public var problems: PluginLog { PluginLog(url: root.appendingPathComponent("problems.log")) }
    /// Where archives are unpacked and looked at. Beside `installed`, so that moving there is one step.
    var incoming: URL { root.appendingPathComponent("incoming", isDirectory: true) }
    var runs: PluginRuns { PluginRuns(folder: root.appendingPathComponent("running")) }

    /// Ends the plugins that a crash of the app left running. Not for the main thread.
    public func endLeftovers() { runs.endLeftovers() }
}

/// Keeps one plugin going: starts it when it is first needed, and again when
/// it ends by itself, until it has done that too often.
public final class PluginSupervisor: @unchecked Sendable {
    public enum Status: Equatable, Sendable {
        case off
        /// It has not been needed yet.
        case idle
        case starting
        case running
        /// It could not be found out whether it may start. That is tried again
        /// after a while, and by the next call.
        case waiting(PluginEnding)
        /// It crashed too often, or cannot be used. It stays so until the user restarts it.
        case stopped(PluginEnding)
    }

    /// The crash that leaves it off is the `crashes`th within `window` seconds.
    public struct Patience: Sendable {
        public var crashes = 3
        public var window: TimeInterval = 5 * 60
        /// How long after a check that could not be done it is tried again.
        /// Twice as long each time, up to `longestRetry`.
        public var retry: TimeInterval = 5
        public var longestRetry: TimeInterval = 60

        public init() {}
    }

    public let plugin: Plugin
    public let log: PluginLog
    private let folders: PluginFolders
    private let appVersion: String
    private let patience: Patience
    private let limits: PluginConnection.Limits
    private let settings: PluginConnection.Settings
    private let accounts: PluginConnection.Accounts
    private let objection: @Sendable () -> PluginObjection?
    private let onRefused: @Sendable (PluginAccount, JSON) -> Void
    private let onUpdate: @Sendable (PluginUpdate) -> Void
    private let onKeep: Keep?
    private let onOpen: @Sendable (URL) async -> Bool
    /// Called when `status` may have changed, on any thread.
    private let onChange: @Sendable () -> Void

    private struct State {
        var status: Status
        var connection: PluginConnection?
        /// The last run there was, over or not: the next one waits for its process to be gone.
        var last: PluginConnection?
        /// How things stand in the app, for one that lists events.
        var context: PluginContext?
        /// Tells what an earlier run still has to say from the present one's.
        var run = 0
        var crashes: [DispatchTime] = []
        /// How long to wait after the next check that cannot be done; nil for the first.
        var retry: TimeInterval?
    }
    private let state: OSAllocatedUnfairLock<State>

    /// Has a secret field of the plugin's kept, or removed with no value. See `PluginConnection.Events.keep`.
    public typealias Keep = @Sendable (_ field: String, _ value: String?, _ done: @escaping @Sendable (String?) -> Void) -> Void

    /// `objection` is asked before each start, off the main thread: why the
    /// plugin must not be started, or nil. `onRefused` hears, on any thread, of
    /// what the plugin says an account was kept out of, and `onUpdate` of its news.
    /// `onKeep` is called on the plugin's queue as it asks to have a secret
    /// kept, and must not wait. `onOpen` opens a page the plugin may have opened.
    public init(
        _ plugin: Plugin, isOn: Bool, folders: PluginFolders, appVersion: String, patience: Patience = Patience(),
        limits: PluginConnection.Limits = .init(), objection: @escaping @Sendable () -> PluginObjection? = { nil },
        settings: @escaping PluginConnection.Settings = { .init() },
        accounts: @escaping PluginConnection.Accounts = { [:] },
        onRefused: @escaping @Sendable (PluginAccount, JSON) -> Void = { _, _ in },
        onUpdate: @escaping @Sendable (PluginUpdate) -> Void = { _ in },
        onKeep: Keep? = nil, onOpen: @escaping @Sendable (URL) async -> Bool = { _ in false },
        onChange: @escaping @Sendable () -> Void = {}
    ) {
        self.plugin = plugin
        self.folders = folders
        self.appVersion = appVersion
        self.patience = patience
        self.limits = limits
        self.settings = settings
        self.accounts = accounts
        self.objection = objection
        self.onRefused = onRefused
        self.onUpdate = onUpdate
        self.onKeep = onKeep
        self.onOpen = onOpen
        self.onChange = onChange
        log = PluginLog(url: folders.log(plugin.manifest.id))
        state = OSAllocatedUnfairLock(uncheckedState: State(status: isOn ? .idle : .off))
    }

    public var status: Status { state.withLock { $0.status } }

    /// Asks the plugin, starting it if need be. See `PluginConnection.call`.
    /// A call that fails is never sent again.
    public func call(_ method: PluginMethod, _ params: JSON = [:]) async throws -> JSON {
        await updateAccounts()
        return try await connection().call(method, params)
    }

    public func stream(_ method: PluginMethod, _ params: JSON = [:]) async throws -> PluginStream {
        await updateAccounts()
        return try connection().stream(method, params)
    }

    private func connection() throws -> PluginConnection {
        try state.withLock { state in
            switch state.status {
            case .off: throw PluginError.off
            case .stopped(let ending): throw PluginError.ended(ending, .notSent)
            case .idle, .starting, .running, .waiting: return state.connection ?? connect(&state)
            }
        }
    }

    /// Makes a connection, which does not start the plugin yet. Under the lock.
    private func connect(_ state: inout State) -> PluginConnection {
        state.run += 1
        let run = state.run
        let unknownEvents = plugin.manifest.unknownEvents
        var events = PluginConnection.Events(
                log: { [log] in log.add($0) },
                started: { [weak self, folders, log] pid in
                    folders.runs.add(pid)
                    log.note("Started, process \(pid).")
                    for event in unknownEvents { log.note("TTYrant does not have the event \"\(event)\".") }
                    self?.set(.starting, in: run)
                },
                ready: { [weak self] in
                    self?.state.withLock { if $0.run == run { $0.retry = nil } }
                    self?.set(.running, in: run)
                },
                ended: { [weak self, log] ending in
                    log.note(ending.sentence)
                    self?.ended(ending, run)
                },
                refused: onRefused,
                updated: onUpdate,
                exited: { [folders] pid in folders.runs.remove(pid) })
        if let onKeep { events.keep = onKeep }
        events.open = onOpen
        // After the last run, whose process may still be there: see `PluginConnection.init`.
        let connection = PluginConnection(
            plugin, dataFolder: folders.data(plugin.manifest.id), appVersion: appVersion, limits: limits,
            objection: objection, settings: settings, accounts: accounts, events: events, after: state.last)
        state.connection = connection
        state.last = connection
        if let context = state.context { connection.update(context) }
        return connection
    }

    private func set(_ status: Status, in run: Int) {
        state.withLock { if $0.run == run, $0.connection != nil { $0.status = status } }
        onChange()
    }

    private func ended(_ ending: PluginEnding, _ run: Int) {
        let next = state.withLock { state -> PluginConnection? in
            // One the user stopped or restarted has been seen to.
            guard state.run == run, state.connection != nil else { return nil }
            state.connection = nil
            if case .unchecked = ending {
                state.status = .waiting(ending)
                let delay = state.retry ?? patience.retry
                state.retry = min(delay * 2, patience.longestRetry)
                retry(after: delay, run)
                return nil
            }
            let now = DispatchTime.now()
            state.crashes = state.crashes.filter { $0 + patience.window > now }
            if ending.isCrash { state.crashes.append(now) }
            guard ending.isCrash, state.crashes.count < patience.crashes else {
                state.status = .stopped(ending)
                return nil
            }
            state.status = .starting
            return connect(&state)
        }
        if let next {
            next.start()
        } else if ending.isCrash, case .stopped = status {
            log.note("It stopped too often and stays off until it is restarted.")
        }
        onChange()
    }

    /// Starts it again after `delay`, unless something else happened to it meanwhile.
    private func retry(after delay: TimeInterval, _ run: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let next = state.withLock { state -> PluginConnection? in
                guard state.run == run, case .waiting = state.status, state.connection == nil else { return nil }
                return self.connect(&state)
            }
            next?.start()
        }
    }

    /// Whether it runs or is about to, so that it has to hear of changed settings.
    public var isUp: Bool { state.withLock { $0.connection != nil } }

    public func update(_ settings: PluginSettingValues) {
        state.withLock { $0.connection }?.update(settings)
    }

    /// Tells the plugin of an event its manifest lists, starting it if need
    /// be. One that is off, has stopped or cannot be checked now misses it.
    public func send(_ event: PluginEvent) {
        guard plugin.manifest.events.contains(event.name) else { return }
        let connection = state.withLock { state -> PluginConnection? in
            switch state.status {
            case .idle, .starting, .running: state.connection ?? connect(&state)
            case .off, .waiting, .stopped: nil
            }
        }
        connection?.send(event)
    }

    /// Keeps how things stand in the app for a plugin that lists events or
    /// has pull requests or tickets, and tells it if it runs. It is started for
    /// this only when there may be some of those to keep up with. `context` has
    /// the tickets of this plugin alone.
    public func update(_ context: PluginContext) {
        let (hasPulls, hasTickets) = (has(.pulls), has(.tickets))
        guard hasPulls || hasTickets || !plugin.manifest.events.isEmpty else { return }
        var told = context
        if !hasPulls { told = told.withoutPulls }
        if !hasTickets { told = told.withoutTickets }
        // The user is told that a plugin sees these by its events and its pull requests only.
        if !hasPulls, plugin.manifest.events.isEmpty { told = told.withoutWork }
        let context = told
        state.withLock { state in
            state.context = context
            return state.connection
        }?.update(context)
        startToKeepUp()
    }

    private func has(_ role: PluginRole) -> Bool { plugin.manifest.declares(nil, for: role.rawValue) }

    /// Starts one that has not been started yet when the context has pull
    /// requests for it, or branches that may have one, or tickets on screen:
    /// they are to be kept up with also while nothing happens.
    private func startToKeepUp() {
        let hasPulls = has(.pulls)
        let connection = state.withLock { state -> PluginConnection? in
            guard case .idle = state.status, state.connection == nil, let context = state.context else { return nil }
            let hasWork = hasPulls && context.agents.contains { agent in
                agent.pulls?.isEmpty == false || agent.folders.contains { $0.branch != nil && !$0.isDefaultBranch }
            }
            guard hasWork || context.shownTickets?.isEmpty == false || context.openTickets?.isEmpty == false else { return nil }
            return connect(&state)
        }
        connection?.start()
    }

    /// Has a running plugin hear of its accounts if they changed. Also done
    /// before each call, as a token's time may be up by then.
    public func updateAccounts() async {
        await state.withLock { $0.connection }?.updateAccounts()
    }

    /// Returns once no process of the plugin's is left from a run that was
    /// stopped or has ended, and all such a run had to say has been taken.
    /// A run that goes on is not waited for.
    public func gone() async {
        let (last, current) = state.withLock { ($0.last, $0.connection) }
        if let last, last !== current { await last.gone() }
    }

    /// Stops it when it runs, and waits until its process is gone. It
    /// starts again when it is next needed.
    public func halt() async {
        let old = state.withLock { state -> PluginConnection? in
            defer { state.connection = nil }
            switch state.status {
            case .starting, .running: state.status = .idle
            case .off, .idle, .waiting, .stopped: break
            }
            return state.connection
        }
        old?.stop()
        await gone()
        onChange()
    }

    /// At the user's word: forgets the crashes and starts it, also when it is
    /// running. The new run starts once the process of the old one is gone.
    public func restart() {
        guard plugin.manifest.program != nil else { return }
        let (old, new) = state.withLock { state -> (PluginConnection?, PluginConnection?) in
            guard state.status != .off else { return (nil, nil) }
            let old = state.connection
            state.crashes = []
            state.retry = nil
            state.status = .starting
            return (old, connect(&state))
        }
        old?.stop()
        new?.start()
        onChange()
    }

    public func turn(on: Bool) {
        let old = state.withLock { state -> PluginConnection? in
            guard on != (state.status != .off) else { return nil }
            state.status = on ? .idle : .off
            state.crashes = []
            state.retry = nil
            defer { state.connection = nil }
            return state.connection
        }
        old?.stop()
        if on { startToKeepUp() }
        onChange()
    }

    /// Stops these plugins as the app quits, and waits until they are gone,
    /// but no longer than `limit`. One that is still there then is ended at
    /// the next launch.
    public static func stopForQuit(_ supervisors: [PluginSupervisor], within limit: TimeInterval = 0.5) {
        let group = DispatchGroup()
        // Held until the end: one that is let go of tells nobody that its plugin is gone.
        var connections: [PluginConnection] = []
        for supervisor in supervisors {
            let connection = supervisor.state.withLock { state in
                state.status = .off
                defer { state.connection = nil }
                return state.connection
            }
            guard let connection else { continue }
            connections.append(connection)
            group.enter()
            // Asked at 40 percent of the time and made to at 80.
            connection.stop(grace: limit * 0.4) { group.leave() }
        }
        withExtendedLifetime(connections) { _ = group.wait(timeout: .now() + limit) }
    }
}

extension PluginEnding {
    /// What happened, for the user and the log.
    public var sentence: String {
        switch self {
        case .stopped: "Stopped by TTYrant."
        case .unfit(let reason), .unchecked(let reason): reason
        case .exited(let code): "It ended by itself, with code \(code)."
        case .killed(let signal): "It crashed: \(String(cString: strsignal(signal)))."
        case .hung: "It stopped answering, and was ended."
        case .flooded: "It sent far more than it was asked for, and was ended."
        }
    }
}
