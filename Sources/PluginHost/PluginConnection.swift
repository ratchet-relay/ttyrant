import Foundation
import os
import PluginKit
import TTYrantKit

/// One run of a plugin: started by the first call, over when its process is.
///
/// Calls can be made from anywhere, the main actor too, and never block.
/// The process, its pipes, the messages and the timers are all handled on a
/// queue of the connection's own.
public final class PluginConnection: @unchecked Sendable {
    public struct Limits: Sendable {
        /// How long the plugin has to answer the greeting.
        public var start: TimeInterval = 10
        /// How long after a cancel it may stay silent before it counts as hung.
        public var silence: TimeInterval = 10
        /// How long it has to end by itself after its input is closed, before it is asked to: it may have
        /// something to finish that must not be cut off, such as the renewal of a token. One with
        /// nothing under way ends at once. As the app quits it gets far less: see `stop(grace:)`.
        public var finish: TimeInterval = 15
        /// How long it has to end after being asked to.
        public var stop: TimeInterval = 1
        /// The longest secret it can have kept.
        public var secret = 64 << 10
        /// The most one message may hold.
        public var line = 16 << 20
        /// The most that may wait for it to read.
        public var queued = 16 << 20
        /// The most it may send in `junkWindow` that nobody asked for, updates included.
        public var junk = 16 << 20
        public var junkWindow: TimeInterval = 60
        /// The most of one stream that may wait to be taken.
        public var unread = 4 << 20

        public init() {}
    }

    /// What its owner hears of. Called on the connection's queue, never on the main thread.
    struct Events: Sendable {
        /// What the plugin prints as errors, and what the host has to say of it.
        var log: @Sendable (Data) -> Void = { _ in }
        /// Its process has started.
        var started: @Sendable (pid_t) -> Void = { _ in }
        /// It has answered the greeting.
        var ready: @Sendable () -> Void = {}
        /// It takes no more calls. Once, and before the calls under way fail,
        /// so that one made in answer to that already goes to the next run.
        var ended: @Sendable (PluginEnding) -> Void = { _ in }
        /// An account it asks for was kept out of something: which, and how.
        var refused: @Sendable (PluginAccount, JSON) -> Void = { _, _ in }
        /// It has news of a role it has.
        var updated: @Sendable (PluginUpdate) -> Void = { _ in }
        /// Its process is gone.
        var exited: @Sendable (pid_t) -> Void = { _ in }
        /// It asks to have a kept field of its own account kept, or removed with no
        /// value. Called as the line is received, in the order of the lines:
        /// the save has to count as under way from then on. `done` is called
        /// once, from anywhere, with nil when it is written or with why it is not.
        var keep: @Sendable (_ field: String, _ value: String?, _ done: @escaping @Sendable (String?) -> Void) -> Void = {
            _, _, done in done("TTYrant keeps no secrets for it.")
        }
        /// It asks to have this page opened in the browser, and may: whether it opened.
        var open: @Sendable (URL) async -> Bool = { _ in false }
    }

    public typealias Settings = @Sendable () async -> PluginSettingValues
    public typealias Accounts = @Sendable () async -> [String: JSON]

    private enum State {
        case idle, starting, ready
        case ended(PluginEnding)
    }

    public let plugin: Plugin
    private let dataFolder: URL
    private let appVersion: String
    /// The plugin's settings, asked for as it starts: a secret may have to be
    /// read first, and macOS may ask the user about that.
    private let settings: Settings
    /// The accounts its manifest asks for, as they are when this is called.
    private let accounts: Accounts
    private let limits: Limits
    private let interpreters: PluginInterpreters
    private let events: Events
    /// Asked before the plugin starts: why it must not, or nil.
    private let objection: @Sendable () -> PluginObjection?

    private let queue: DispatchQueue
    private let lastID = OSAllocatedUnfairLock(initialState: 0)
    private static let greetingID = 0
    /// Marks the context among what waits to be written. No call has it.
    private static let contextID = -1
    private let lastAccountsAsk = OSAllocatedUnfairLock(initialState: 0)

    // On `queue`:
    private var state = State.idle
    private var process: PluginProcess?
    /// Whether its settings changed since it began to start: they are
    /// gathered again once it is greeted, as those of the greeting may be older.
    private var hasNewerSettings = false
    /// Whether it has been greeted and its settings are being read again. Until it was told
    /// them, calls, events and the context wait: none must reach it ahead of the settings
    /// they were made after.
    private var isCatchingUp = false
    /// What it was last told of its settings, and how often it was told.
    private var toldSettings: PluginSettingValues?
    private var timesTold = 0
    /// Whether it has answered the greeting, in which case it is this plugin and can have secrets kept.
    private var wasReady = false
    /// Whether the app is quitting, and takes nothing from it any more.
    private var isQuitting = false
    /// Whether nothing more is read from it: it sent a line that is too long, or too much after its end.
    private var isDeaf = false
    private var bytesAfterEnd = 0
    /// The accounts it has, or gets with the greeting.
    private var knownAccounts: [String: JSON] = [:]
    /// Which asking they came from: one begun earlier may be answered later.
    private var accountsAsk = 0
    private var splitter: LineSplitter
    private var calls: [Int: PendingCall] = [:]
    /// Calls made before the plugin was ready, in order.
    private var held: [PendingCall] = []
    /// The events that came before it was ready.
    private var heldEvents: [Data] = []
    private var isMissingEvents = false
    /// How things stand in the app; nil when it is not to be told.
    private var context: PluginContext?
    /// Calls the app gave up on and the plugin has yet to answer.
    private var canceled: [Int: DispatchWorkItem] = [:]
    private var greetingTimer: DispatchWorkItem?
    /// How long each step of stopping gets as the app quits; nil otherwise.
    private var grace: TimeInterval?
    /// When it last sent something that was asked for.
    private var lastHeard = DispatchTime.now()
    private var junkSince = DispatchTime.now()
    private var junkBytes = 0
    private var junkLines = 0
    /// Who waits for the process to be gone.
    private var onceGone: [@Sendable () -> Void] = []
    /// The run before this one, until its process is gone: this one starts only then.
    private let predecessor: OSAllocatedUnfairLock<PluginConnection?>

    /// `predecessor` is the run of the same plugin before this one. This one
    /// starts only once that one's process is gone: until then it may still
    /// have a secret kept, which this one has to be given.
    init(
        _ plugin: Plugin, dataFolder: URL, appVersion: String, limits: Limits = Limits(),
        interpreters: PluginInterpreters = .standard, objection: @escaping @Sendable () -> PluginObjection? = { nil },
        settings: @escaping Settings = { .init() }, accounts: @escaping Accounts = { [:] }, events: Events = Events(),
        after predecessor: PluginConnection? = nil
    ) {
        self.plugin = plugin
        self.limits = limits
        self.predecessor = OSAllocatedUnfairLock(uncheckedState: predecessor)
        self.interpreters = interpreters
        self.events = events
        self.dataFolder = dataFolder
        self.appVersion = appVersion
        self.settings = settings
        self.accounts = accounts
        self.objection = objection
        splitter = LineSplitter(limit: limits.line)
        queue = DispatchQueue(label: "ttyrant.plugin.\(plugin.manifest.id)", qos: .utility)
    }

    deinit {
        // Nobody can ask it anything any more. One that was stopped is given its time.
        if let process, !hasEnded { queue.async { process.signal(SIGKILL) } }
    }

    // MARK: Asking

    /// Asks the plugin, starting it if need be. Canceling the task cancels
    /// the call, on both sides. Throws a `PluginError`.
    public func call(_ method: PluginMethod, _ params: JSON = [:]) async throws -> JSON {
        let call = try makeCall(method, params, isStream: false)
        return try await withTaskCancellationHandler {
            await wait(for: call)
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: call.result ?? .failure(.canceled(.unknown))) }
            }
        } onCancel: {
            giveUp(call)
        }
    }

    /// Asks for a result that comes in parts.
    public func stream(_ method: PluginMethod, _ params: JSON = [:]) throws -> PluginStream {
        PluginStream(hold: .init(call: try makeCall(method, params, isStream: true), connection: self))
    }

    private func makeCall(_ method: PluginMethod, _ params: JSON, isStream: Bool) throws -> PendingCall {
        guard plugin.manifest.declares(method.capability, for: method.role) else { throw PluginError.notDeclared }
        let id = lastID.withLock { last in
            last += 1
            return last
        }
        let call = try PendingCall(id: id, method: method, params: params, isStream: isStream)
        queue.async { self.begin(call) }
        return call
    }

    private func wait(for call: PendingCall) async {
        await withCheckedContinuation { continuation in
            queue.async { call.wait(continuation) }
        }
    }

    func nextPart(of call: PendingCall) async throws -> [JSON]? {
        try await withTaskCancellationHandler {
            await wait(for: call)
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let part = call.takePart() { return continuation.resume(returning: part) }
                    continuation.resume(with: Result { try call.result.map { _ = try $0.get() } }.map { nil })
                }
            }
        } onCancel: {
            giveUp(call)
        }
    }

    /// The caller no longer wants the answer. Does nothing for a call that is over.
    func giveUp(_ call: PendingCall) {
        queue.async {
            call.isGivenUp = true
            self.abandon(call) { .canceled($0) }
        }
    }

    /// Starts the plugin without asking it anything yet.
    func start() {
        queue.async { if case .idle = self.state { self.launch() } }
    }

    /// Tells it that its settings changed. One that has not started gets them
    /// as it does, and one that is starting has them read again once it has.
    func update(_ settings: PluginSettingValues) {
        queue.async {
            guard !self.hasEnded else { return }
            if case .ready = self.state {
                self.tell(settings)
            } else if case .starting = self.state {
                // Not kept for the greeting: these may have been gathered before the
                // run before this one had its last secret kept.
                self.hasNewerSettings = true
            }
        }
    }

    private func tell(_ settings: PluginSettingValues) {
        guard let process, let params = try? JSON(encoding: settings),
            let line = try? PluginMessage.notification(PluginMessage.settings, params).line()
        else { return }
        toldSettings = settings
        timesTold += 1
        process.send(line, for: nil)
    }

    /// Tells it that something happened, starting it if need be. Calls come
    /// first: with too much waiting for it to read, it does not hear of it.
    func send(_ event: PluginEvent) {
        queue.async {
            guard !self.hasEnded, let params = try? JSON(encoding: event),
                let line = try? PluginMessage.notification(PluginMessage.event, params).line()
            else { return }
            guard self.waitingBytes + line.count <= self.limits.queued / 2 else {
                if !self.isMissingEvents { self.note("It reads too slowly, and misses events.") }
                self.isMissingEvents = true
                return
            }
            self.isMissingEvents = false
            if self.takesCalls {
                self.process?.send(line, for: nil)
            } else {
                self.heldEvents.append(line)
                if case .idle = self.state { self.launch() }
            }
        }
    }

    /// Tells it how things stand. One that has not started is told as it does.
    func update(_ context: PluginContext) {
        queue.async {
            guard !self.hasEnded, context != self.context else { return }
            self.context = context
            if self.takesCalls { self.sendContext() }
        }
    }

    /// Takes the place of an earlier one that still waits to be written.
    private func sendContext() {
        guard let process, let context, let params = try? JSON(encoding: context),
            let line = try? PluginMessage.notification(PluginMessage.context, params).line()
        else { return }
        _ = process.withdraw(Self.contextID)
        process.send(line, for: Self.contextID)
    }

    private var waitingBytes: Int {
        (process?.queuedBytes ?? 0) + held.reduce(0) { $0 + $1.line.count } + heldEvents.reduce(0) { $0 + $1.count }
    }

    /// Tells it of its accounts if they are not what it was last told. A call
    /// made after this gets to the plugin after them. One that asked is told in any case.
    func updateAccounts(asAsked: Bool = false) async {
        guard !plugin.manifest.accounts.isEmpty else { return }
        let ask = lastAccountsAsk.withLock { last in
            last += 1
            return last
        }
        let accounts = await accounts()
        queue.async {
            guard !self.hasEnded else { return }
            if ask > self.accountsAsk {
                self.accountsAsk = ask
                guard accounts != self.knownAccounts || asAsked else { return }
                self.knownAccounts = accounts
            } else if !asAsked {
                return
            }
            let message = PluginMessage.notification(PluginMessage.accounts, .object(self.knownAccounts))
            if let process = self.process, let line = try? message.line() { process.send(line, for: nil) }
        }
    }

    /// Ends the plugin: closes its input, then asks it to end, then makes it.
    /// It has `Limits.finish` to end by itself, and what it asks to have kept
    /// until its process is gone is kept.
    ///
    /// With a `grace`, the app is quitting: that is how long each of the
    /// first two steps gets, and nothing is taken from the plugin any more.
    public func stop(grace: TimeInterval? = nil, onceGone: (@Sendable () -> Void)? = nil) {
        queue.async {
            if let grace {
                self.grace = grace
                self.isQuitting = true
            }
            self.end(.stopped)
            guard let onceGone else { return }
            if self.process == nil { onceGone() } else { self.onceGone.append(onceGone) }
        }
    }

    /// Returns once its process is gone, and that of the run before it. One
    /// that never started is gone when it has ended.
    func gone() async {
        await runBeforeIsGone()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.hasEnded, self.process == nil {
                    continuation.resume()
                } else {
                    self.onceGone.append { continuation.resume() }
                }
            }
        }
    }

    private func runBeforeIsGone() async {
        guard let before = predecessor.withLock({ $0 }) else { return }
        await before.gone()
        // Let go of, so that the runs do not hold each other for good.
        predecessor.withLock { if $0 === before { $0 = nil } }
    }

    // MARK: On the queue

    private func begin(_ call: PendingCall) {
        if call.isGivenUp { return call.finish(.failure(.canceled(.notSent))) }
        if case .ended(let ending) = state { return call.finish(.failure(.ended(ending, .notSent))) }
        guard waitingBytes + call.line.count <= limits.queued else { return call.finish(.failure(.busy)) }

        calls[call.id] = call
        // Until there is a process, its settings are being read, which may wait
        // for the user: `launch` starts the time of the calls held meanwhile.
        if process != nil { restartTimer(of: call) }
        if takesCalls {
            process?.send(call.line, for: call.id)
        } else {
            held.append(call)
            if case .idle = state { launch() }
        }
    }

    private func restartTimer(of call: PendingCall) {
        call.timer?.cancel()
        call.timer = after(call.method.timeLimit) { [weak call] connection in
            guard let call else { return }
            connection.note("\(call.method.wireName) took too long.")
            connection.abandon(call) { .timedOut($0) }
        }
    }

    private func after(_ delay: TimeInterval, _ work: @escaping (PluginConnection) -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem { [weak self] in self.map(work) }
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    /// Fails a call and sees to it that the plugin stops working on it.
    private func abandon(_ call: PendingCall, because error: (PluginError.Outcome) -> PluginError) {
        guard calls.removeValue(forKey: call.id) != nil else { return }
        guard !takeBack(call) else { return call.finish(.failure(error(.notSent))) }
        call.finish(.failure(error(call.method.changes ? .unknown : .nothingChanged)))

        if let line = try? PluginMessage.notification(PluginMessage.cancel, ["id": .integer(call.id)]).line() {
            process?.send(line, for: nil)
        }
        let asked = DispatchTime.now()
        canceled[call.id] = after(limits.silence) { connection in
            guard connection.canceled.removeValue(forKey: call.id) != nil else { return }
            if connection.lastHeard < asked {
                connection.end(.hung)
            } else {
                connection.note("\(call.method.wireName) was canceled, and the plugin never said it stopped.")
            }
        }
    }

    /// Whether the plugin has not been sent any of the call, which it then never is.
    private func takeBack(_ call: PendingCall) -> Bool {
        if let index = held.firstIndex(where: { $0 === call }) {
            held.remove(at: index)
            return true
        }
        return process?.withdraw(call.id) ?? true
    }

    private func launch() {
        state = .starting
        Task { [weak self, settings, queue] in
            // First, and the settings only then: they have what the last run had kept.
            await self?.runBeforeIsGone()
            let settings = await settings()
            await self?.updateAccounts()
            queue.async { [weak self] in self?.launch(with: settings) }
        }
    }

    private func launch(with settings: PluginSettingValues) {
        // It may have been stopped meanwhile.
        guard case .starting = state, process == nil else { return }
        // Last thing before it starts: reading the settings may have taken a while.
        switch objection() {
        case .unfit(let reason): return end(.unfit(reason))
        case .unknown(let reason): return end(.unchecked(reason))
        case nil: break
        }
        do {
            let greeting = PluginGreeting(
                api: plugin.manifest.api, app: appVersion, dataFolder: dataFolder.path,
                settings: settings, accounts: knownAccounts)
            let command = try plugin.command(interpreters: interpreters)
            try PrivateFiles.createFolder(at: dataFolder)
            let process = try PluginProcess(
                command: command, environment: Self.environment(), directory: plugin.folder.path, queue: queue,
                onOutput: { [weak self] in self?.received($0) },
                onErrors: { [events] in events.log($0) },
                onExit: { [weak self, events] exit, pid in
                    self?.exited(exit)
                    events.exited(pid)
                })
            self.process = process
            toldSettings = settings
            for call in held { restartTimer(of: call) }
            events.started(process.pid)
            process.send(
                try PluginMessage.request(Self.greetingID, PluginMessage.initialize, JSON(encoding: greeting)).line(),
                for: nil)
        } catch let problem as PluginManifest.Problem {
            return end(.unfit(problem.description))
        } catch let failure as PluginProcess.LaunchError {
            return end(.unfit("It could not be started: \(String(cString: strerror(failure.code)))."))
        } catch {
            return end(.unfit("It could not be started: \(error.localizedDescription)"))
        }
        greetingTimer = after(limits.start) { connection in
            connection.note("It did not answer the greeting in time.")
            connection.end(.hung)
        }
    }

    /// The app's own, without what TTYrant sets for the shells in its panes.
    private static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TTYRANT_") }
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        return environment
    }

    private func received(_ bytes: Data) {
        guard !isDeaf else { return }
        do {
            for line in try splitter.add(bytes) {
                if hasEnded { received(lineAfterEnd: line) } else { received(line: line) }
            }
        } catch {
            isDeaf = true
            guard !hasEnded else { return }
            note("It sent a message of more than \(limits.line) bytes.")
            end(.flooded)
        }
    }

    /// What a run says after it has ended, whatever ended it, is dropped but
    /// for what it asks to have kept: a renewed token, which it got as it was
    /// stopped or had sent before it was killed, would be lost with it, and
    /// the one before it is dead. Not as the app quits.
    private func received(lineAfterEnd line: Data) {
        bytesAfterEnd += max(line.count, 64)
        guard bytesAfterEnd <= limits.junk else {
            isDeaf = true
            process?.signal(SIGKILL)
            return
        }
        guard wasReady, !isQuitting, line.first == UInt8(ascii: "{"), let message = PluginMessage(line: line),
            message.method == PluginMessage.keepSecret, let id = message.id
        else { return }
        keep(id, message.params)
    }

    private var hasEnded: Bool {
        if case .ended = state { true } else { false }
    }

    private func received(line: Data) {
        // The first byte tells most junk apart without the cost of parsing it.
        guard line.first == UInt8(ascii: "{"), let message = PluginMessage(line: line) else { return junk(line) }
        if let method = message.method, let id = message.id {
            // Something it asks of the app, with an id of its own.
            guard isWithinLimit(line) else { return }
            guard case .ready = state else { return ignore(line, message) }
            switch method {
            case PluginMessage.keepSecret: keep(id, message.params)
            case PluginMessage.openPage: open(id, message.params)
            default:
                ignore(line, message)
                answer(id, failing: PluginMessage.methodNotFoundCode, "TTYrant has no such method.")
            }
        } else if message.method == PluginMessage.stream {
            guard let id = message.params?["id"]?.integer, let call = calls[id], call.isStream,
                case .array(let items) = message.params?["items"]
            else { return junk(line, message) }
            lastHeard = .now()
            guard call.unreadBytes + line.count <= limits.unread else { return abandon(call) { .tooFarBehind($0) } }
            restartTimer(of: call)
            call.add(items, bytes: line.count)
        } else if message.method == PluginMessage.refused {
            guard let account = message.params?["account"]?.text.flatMap(PluginAccount.init(rawValue:)),
                plugin.manifest.accounts.contains(account), let refusal = message.params?["refusal"]
            else { return junk(line, message) }
            events.refused(account, refusal)
        } else if message.method == PluginMessage.accounts, !plugin.manifest.accounts.isEmpty {
            guard isWithinLimit(line) else { return }
            Task { [weak self] in await self?.updateAccounts(asAsked: true) }
        } else if message.method == PluginMessage.update {
            guard let update = PluginUpdate(message.params),
                update.role == PluginUsage.role || plugin.manifest.provides[update.role] != nil
            else { return junk(line, message) }
            guard isWithinLimit(line) else { return }
            lastHeard = .now()
            events.updated(update)
        } else if message.method == nil, let id = message.id {
            if id == Self.greetingID, case .starting = state {
                greeted(message)
            } else if let call = calls.removeValue(forKey: id) {
                lastHeard = .now()
                call.finish(
                    message.error.map { .failure(.refused(code: $0.code, message: $0.message)) }
                        ?? .success(message.result ?? .null))
            } else if let timer = canceled.removeValue(forKey: id) {
                lastHeard = .now()
                timer.cancel()
            } else {
                junk(line, message)
            }
        } else {
            junk(line, message)
        }
    }

    // MARK: What the plugin asks

    private func keep(_ id: Int, _ params: JSON?) {
        let value: String?
        switch params?["value"] {
        case nil, .null?: value = nil
        case .string(let text)? where text.utf8.count <= limits.secret: value = text
        default:
            refuse("It asked to keep something that is not a text, or is too long.")
            return answer(id, failing: PluginMessage.invalidParamsCode, "The value is not a text, or is too long.")
        }
        // Not a secret the user types in: that one is written by the user alone, by a way of its own,
        // and a save from the plugin could cross it or bring back what the user has just removed.
        guard let field = params?["field"]?.text,
            plugin.manifest.settings?.account?.kept.contains(where: { $0.id == field }) == true
        else {
            refuse("It asked to keep a secret that is not a kept field of its own account.")
            return answer(id, failing: PluginMessage.invalidParamsCode, "That is not a kept field of this plugin's account.")
        }
        events.keep(field, value) { [weak self] problem in
            self?.queue.async {
                if let problem {
                    self?.answer(id, failing: PluginMessage.failedCode, problem)
                } else {
                    self?.answer(id, .null)
                }
            }
        }
    }

    /// Only while a button the user pressed is being handled, once for each press.
    private func open(_ id: Int, _ params: JSON?) {
        guard let press = calls.values.first(where: { $0.method == PluginSettings.press && !$0.hasOpenedPage }) else {
            refuse("It asked to open a page, which it may do once while a button that was pressed is handled.")
            return answer(
                id, failing: PluginMessage.notAllowedCode,
                "A page is opened only while a button the user pressed is being handled, and once.")
        }
        guard let url = params?["url"]?.text.flatMap(plugin.manifest.pages.address) else {
            refuse("It asked to open a page that its manifest does not allow.")
            return answer(
                id, failing: PluginMessage.invalidParamsCode,
                "The address has to be https, on a host the manifest lists under \"pages\", with no user name and the default port.")
        }
        press.hasOpenedPage = true
        Task { [weak self, events] in
            let opened = await events.open(url)
            self?.queue.async { self?.answer(id, ["opened": .bool(opened)]) }
        }
    }

    /// Answers something the plugin asked. One whose input is closed does not hear it.
    private func answer(_ id: Int, _ result: JSON) {
        if let line = try? PluginMessage.answer(id, result).line() { process?.send(line, for: nil) }
    }

    private func answer(_ id: Int, failing code: Int, _ message: String) {
        if let line = try? PluginMessage.failure(id, .init(code: code, message: message)).line() {
            process?.send(line, for: nil)
        }
    }

    /// Notes that it was not done as asked, never with what it asked for:
    /// that may be a token in the wrong place.
    private func refuse(_ text: String) {
        junkLines += 1
        if junkLines <= 20 { note(text) }
    }

    private func greeted(_ message: PluginMessage) {
        greetingTimer?.cancel()
        if let error = message.error { return end(.unfit("It would not start: \(error.message)")) }
        guard let introduction = try? message.result?.decoded(as: PluginIntroduction.self) else {
            return end(.unfit("It did not say what it is."))
        }
        guard introduction.id == plugin.manifest.id else {
            return end(.unfit("Its program says it is \(introduction.id), not \(plugin.manifest.id)."))
        }
        guard introduction.api == plugin.manifest.api else {
            return end(.unfit("Its program is for version \(introduction.api) of the plugin API, not \(plugin.manifest.api)."))
        }
        state = .ready
        wasReady = true
        events.ready()
        lastHeard = .now()
        guard hasNewerSettings else { return sendWhatWasHeld() }
        hasNewerSettings = false
        isCatchingUp = true
        let told = timesTold
        Task { [weak self, settings, queue] in
            let settings = await settings()
            queue.async {
                guard let self, case .ready = self.state else { return }
                // Told since by whoever changed them: those are newer than these.
                if told == self.timesTold, settings != self.toldSettings { self.tell(settings) }
                self.isCatchingUp = false
                self.sendWhatWasHeld()
            }
        }
    }

    /// Whether what it is asked and told goes to it at once.
    private var takesCalls: Bool {
        if case .ready = state { !isCatchingUp } else { false }
    }

    private func sendWhatWasHeld() {
        sendContext()
        for line in heldEvents { process?.send(line, for: nil) }
        heldEvents = []
        for call in held { process?.send(call.line, for: call.id) }
        held = []
    }

    /// Something nobody asked for, such as a line a library printed. A
    /// little is only logged.
    private func junk(_ line: Data, _ message: PluginMessage? = nil) {
        guard isWithinLimit(line) else { return }
        ignore(line, message)
    }

    /// The names the log may show: the app's own, as a plugin's could be anything.
    private static let methods: Set<String> = [
        PluginMessage.stream, PluginMessage.update, PluginMessage.refused, PluginMessage.accounts,
        PluginMessage.keepSecret, PluginMessage.openPage,
    ]

    /// Logs that a line was ignored, and never what was in it: a broken
    /// request to keep a secret would put a token in the log.
    private func ignore(_ line: Data, _ message: PluginMessage?) {
        junkLines += 1
        guard junkLines <= 20 else { return }
        let method = message?.method.flatMap { Self.methods.contains($0) ? "\($0), " : nil } ?? ""
        note("Ignored: \(method)a line of \(line.count) bytes.")
    }

    /// Counts what nobody asked for, and ends a plugin that sends far too much of it.
    private func isWithinLimit(_ line: Data) -> Bool {
        if DispatchTime.now() > junkSince + limits.junkWindow {
            junkSince = .now()
            junkBytes = 0
            junkLines = 0
        }
        // Short lines cost more than their bytes, and empty ones have to add up too.
        junkBytes += max(line.count, 64)
        guard junkBytes > limits.junk else { return true }
        note("It sent more than \(limits.junk) bytes that nobody asked for.")
        end(.flooded)
        return false
    }

    private func note(_ text: String) {
        events.log(Data("[TTYrant] \(text)\n".utf8))
    }

    private func exited(_ exit: PluginProcess.Exit) {
        switch exit {
        case .code(let code): end(.exited(code: code))
        case .signal(let number): end(.killed(signal: number))
        }
        process = nil
        for tell in onceGone { tell() }
        onceGone = []
    }

    private func end(_ ending: PluginEnding) {
        guard !hasEnded else { return }
        state = .ended(ending)
        events.ended(ending)
        greetingTimer?.cancel()
        for timer in canceled.values { timer.cancel() }
        canceled = [:]
        for call in calls.values {
            let outcome: PluginError.Outcome =
                takeBack(call) ? .notSent : call.method.changes ? .unknown : .nothingChanged
            call.finish(.failure(.ended(ending, outcome)))
        }
        calls = [:]
        held = []
        heldEvents = []
        if let process {
            if ending == .stopped {
                process.closeInput()
                let (asked, made) = grace.map { ($0, 2 * $0) } ?? (limits.finish, limits.finish + limits.stop)
                // They hold the process, not the connection, which may be gone by then.
                queue.asyncAfter(deadline: .now() + asked) { process.signal(SIGTERM) }
                queue.asyncAfter(deadline: .now() + made) { process.signal(SIGKILL) }
            } else {
                process.signal(SIGKILL)
            }
        } else {
            // Never started, and never will be.
            for tell in onceGone { tell() }
            onceGone = []
        }
    }
}
