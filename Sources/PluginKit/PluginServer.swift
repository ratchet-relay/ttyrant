import Foundation

/// A plugin's side of the conversation, for plugins written in Swift: reads
/// the app's messages, runs a handler for each call and sends the answers.
public final class PluginServer: @unchecked Sendable {
    /// Answers one call. Canceling the call cancels the task it runs in.
    public typealias Handler = @Sendable (_ params: JSON, _ call: Call) async throws -> JSON

    /// Hears of an event. They come one at a time, in their order, with the
    /// context: what takes long belongs in a task of its own.
    public typealias EventHandler = @Sendable (_ event: PluginEvent, _ app: App) async -> Void
    /// Hears how things stand in the app, once it started and at each change.
    public typealias ContextHandler = @Sendable (_ context: PluginContext, _ app: App) async -> Void

    /// Hears that the user has changed a setting, which may be its sign-in.
    public typealias SettingsHandler = @Sendable (_ app: App) async -> Void
    /// Hears that an account is another now, or has another token.
    public typealias AccountsHandler = @Sendable (_ app: App) async -> Void

    /// An error for the app to show.
    public struct Refusal: Error {
        public var code: Int
        public var message: String

        public init(code: Int = 1, _ message: String) {
            self.code = code
            self.message = message
        }
    }

    /// What the app has given the plugin, and what it can be told unasked.
    public struct App: Sendable {
        let server: PluginServer
        /// The plugin's own folder, as the app named it.
        public var dataFolder: String { server.dataFolder }
        /// What the user set, as it is now, by the ids in the plugin's manifest.
        public var settings: JSON { server.settings }
        /// The token of an account the manifest asks for, as it is now: a call
        /// that takes long asks again, as a renewed one ends the one before.
        /// Nil when the user is not signed in.
        public func token(for account: String) -> String? { server.accounts[account]?["token"]?.text }

        /// The token of another sign-in, for when the first is refused. It may be another user's.
        public func fallbackToken(for account: String) -> String? { server.accounts[account]?["fallbackToken"]?.text }

        /// Tells the app that the account's first token was refused, for Settings to say so.
        public func refused(_ account: String, _ refusal: JSON) {
            server.write(.notification(PluginMessage.refused, ["account": .string(account), "refusal": refusal]))
        }

        /// Has the app say what its accounts are now, and waits for that, ten
        /// seconds at most: a token may have run out since it was given.
        public func renewAccounts() async { await server.renewAccounts() }

        /// Tells the app news of a role the plugin's manifest has.
        public func send(_ update: PluginUpdate) {
            server.write(.notification(PluginMessage.update, update.params))
        }

        /// Tells the app what the plugin has asked of its platform.
        public func send(_ usage: PluginUsage) {
            guard let content = try? JSON(encoding: usage) else { return }
            send(PluginUpdate(role: PluginUsage.role, content: content))
        }
    }

    /// The call a handler is answering.
    @dynamicMemberLookup
    public struct Call: Sendable {
        let id: Int
        /// Outlives the call: for what goes on after its answer.
        public let app: App

        public subscript<Value>(dynamicMember path: KeyPath<App, Value>) -> Value { app[keyPath: path] }
        public func token(for account: String) -> String? { app.token(for: account) }
        public func fallbackToken(for account: String) -> String? { app.fallbackToken(for: account) }
        public func refused(_ account: String, _ refusal: JSON) { app.refused(account, refusal) }

        /// Sends part of the result ahead of the answer.
        public func send(_ items: [JSON]) {
            app.server.write(.notification(PluginMessage.stream, ["id": .integer(id), "items": .array(items)]))
        }
    }

    private let id: String
    private let version: String?
    private let handlers: [String: Handler]
    private let onEvent: EventHandler?
    private let onContext: ContextHandler?
    private let onSettings: SettingsHandler?
    private let onAccounts: AccountsHandler?
    private enum News {
        case event(PluginEvent), context(PluginContext), settings, accounts
    }
    private let news = AsyncStream.makeStream(of: News.self)
    private let lock = NSLock()
    private let output = NSLock()
    private var running: [Int: Task<Void, Never>] = [:]
    private var folder = ""
    private var values: JSON = [:]
    private var signIns: JSON = [:]

    /// Without a version it answers with the app's, as the plugins that come with the app do.
    public init(
        id: String, version: String? = nil, handlers: [String: Handler], onEvent: EventHandler? = nil,
        onContext: ContextHandler? = nil, onSettings: SettingsHandler? = nil, onAccounts: AccountsHandler? = nil
    ) {
        self.id = id
        self.version = version
        self.handlers = handlers
        self.onEvent = onEvent
        self.onContext = onContext
        self.onSettings = onSettings
        self.onAccounts = onAccounts
    }

    /// Who waits to be told of the accounts.
    private var renewals: [UUID: CheckedContinuation<Void, Never>] = [:]

    fileprivate func renewAccounts() async {
        let id = UUID()
        await withCheckedContinuation { continuation in
            lock.withLock { renewals[id] = continuation }
            write(.notification(PluginMessage.accounts, [:]))
            Task { [self] in
                try? await Task.sleep(for: .seconds(10))
                lock.withLock { renewals.removeValue(forKey: id) }?.resume()
            }
        }
    }

    var dataFolder: String { lock.withLock { folder } }
    var settings: JSON { lock.withLock { values } }
    var accounts: JSON { lock.withLock { signIns } }

    /// Answers calls until the app closes the plugin's input, then exits.
    public func run() -> Never {
        Task.detached { [self] in
            for await one in news.stream {
                switch one {
                case .event(let event): await onEvent?(event, App(server: self))
                case .context(let context): await onContext?(context, App(server: self))
                case .settings: await onSettings?(App(server: self))
                case .accounts: await onAccounts?(App(server: self))
                }
            }
        }
        while let line = readLine(strippingNewline: true) {
            guard let message = PluginMessage(line: Data(line.utf8)), let method = message.method else { continue }
            let params = message.params ?? .null
            if let id = message.id {
                answer(id, method, params)
            } else if method == PluginMessage.cancel, let id = params["id"]?.integer {
                lock.withLock { running[id] }?.cancel()
            } else if method == PluginMessage.settings {
                let isNew = lock.withLock {
                    defer { values = params }
                    return values != params
                }
                if isNew { news.continuation.yield(.settings) }
            } else if method == PluginMessage.accounts {
                let (isNew, waiting) = lock.withLock {
                    defer { (signIns, renewals) = (params, [:]) }
                    return (signIns != params, Array(renewals.values))
                }
                for one in waiting { one.resume() }
                if isNew { news.continuation.yield(.accounts) }
            } else if method == PluginMessage.event {
                // One of a name this plugin was not built with is left out.
                if let event = try? params.decoded(as: PluginEvent.self) { news.continuation.yield(.event(event)) }
            } else if method == PluginMessage.context {
                if let context = try? params.decoded(as: PluginContext.self) { news.continuation.yield(.context(context)) }
            }
        }
        exit(0)
    }

    private func answer(_ call: Int, _ method: String, _ params: JSON) {
        if method == PluginMessage.initialize {
            lock.withLock {
                folder = params["dataFolder"]?.text ?? ""
                values = params["settings"] ?? [:]
                signIns = params["accounts"] ?? [:]
            }
            let introduction = PluginIntroduction(
                api: PluginAPI.version, id: id, version: version ?? params["app"]?.text ?? "0.0.0")
            if let result = try? JSON(encoding: introduction) { write(.answer(call, result)) }
            return
        }
        guard let handler = handlers[method] else {
            write(.failure(call, .init(code: PluginMessage.methodNotFoundCode, message: "There is no method \(method).")))
            return
        }
        // Under the lock, so that the task cannot end before it is noted.
        lock.withLock {
            running[call] = Task.detached { [self] in
                let answer: PluginMessage
                do {
                    answer = .answer(call, try await handler(params, Call(id: call, app: App(server: self))))
                } catch let refusal as Refusal {
                    answer = .failure(call, .init(code: refusal.code, message: refusal.message))
                } catch is CancellationError {
                    answer = .failure(call, .init(code: PluginMessage.canceledCode, message: "Canceled"))
                } catch {
                    answer = .failure(call, .init(code: PluginMessage.internalErrorCode, message: "\(error)"))
                }
                lock.withLock { running[call] = nil }
                write(answer)
            }
        }
    }

    private func write(_ message: PluginMessage) {
        guard let line = try? message.line() else { return }
        // One at a time, so that two answers never mix.
        output.withLock { try? FileHandle.standardOutput.write(contentsOf: line) }
    }
}
