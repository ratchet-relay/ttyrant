import Foundation
import PluginKit

/// Something the app can ask a plugin. The app's own list of these says what
/// each needs, so nothing is asked of a plugin that did not declare it.
public struct PluginMethod: Equatable, Sendable {
    /// The role it belongs to, such as `tickets`.
    public var role: String
    public var name: String
    /// What a plugin must have declared; nil for what every plugin of the role must do.
    public var capability: String?
    /// How long it may take; for a stream, how long it may be quiet.
    public var timeLimit: TimeInterval
    /// Whether it changes something, so that it matters if it got through.
    public var changes: Bool

    public init(role: String, name: String, capability: String? = nil, timeLimit: TimeInterval = 30, changes: Bool = false) {
        self.role = role
        self.name = name
        self.capability = capability
        self.timeLimit = timeLimit
        self.changes = changes
    }

    var wireName: String { role + "/" + name }
}

/// Why a call has no answer.
public enum PluginError: Error, Equatable, Sendable {
    /// What a call that failed may have done. No call is ever sent again by itself.
    public enum Outcome: Equatable, Sendable {
        /// The plugin never got it.
        case notSent
        /// It got it, or part of it, and the call changes nothing.
        case nothingChanged
        /// It may have gone through: the user has to be told so.
        case unknown
    }

    /// The manifest does not declare it.
    case notDeclared
    /// The user has the plugin turned off.
    case off
    /// The plugin answered with an error.
    case refused(code: Int, message: String)
    case timedOut(Outcome)
    case canceled(Outcome)
    /// The plugin ended, or was ended, before it answered.
    case ended(PluginEnding, Outcome)
    /// Too much already waits for the plugin to read it.
    case busy
    /// A stream came in faster than it was taken.
    case tooFarBehind(Outcome)
}

/// How a plugin's process came to its end.
public enum PluginEnding: Equatable, Sendable {
    /// The app stopped it.
    case stopped
    /// It could not be started, or is not what its manifest says. Trying again would not help.
    case unfit(String)
    /// It could not be found out whether it may be started. Trying again can help.
    case unchecked(String)
    case exited(code: Int32)
    case killed(signal: Int32)
    /// It did not answer, not even to say that a call was canceled.
    case hung
    /// It sent too much that nobody asked for, or a message that is too long.
    case flooded

    /// Whether it counts toward leaving the plugin off.
    public var isCrash: Bool {
        switch self {
        case .stopped, .unfit, .unchecked: false
        case .exited, .killed, .hung, .flooded: true
        }
    }
}

/// A call under way. Used only on its connection's queue.
final class PendingCall: @unchecked Sendable {
    let id: Int
    let method: PluginMethod
    let line: Data
    let isStream: Bool

    var isGivenUp = false
    /// Whether the one page a pressed button may have opened was asked for.
    var hasOpenedPage = false
    var timer: DispatchWorkItem?
    /// How it ended, once it has.
    private(set) var result: Result<JSON, PluginError>?
    private var parts: [(items: [JSON], bytes: Int)] = []
    private(set) var unreadBytes = 0
    /// Who waits for the end, or for the next part.
    private var waiter: CheckedContinuation<Void, Never>?

    init(id: Int, method: PluginMethod, params: JSON, isStream: Bool) throws {
        self.id = id
        self.method = method
        self.isStream = isStream
        line = try PluginMessage.request(id, method.wireName, params).line()
    }

    func add(_ items: [JSON], bytes: Int) {
        parts.append((items, bytes))
        unreadBytes += bytes
        wake()
    }

    func finish(_ result: Result<JSON, PluginError>) {
        guard self.result == nil else { return }
        self.result = result
        timer?.cancel()
        timer = nil
        wake()
    }

    func takePart() -> [JSON]? {
        guard !parts.isEmpty else { return nil }
        let part = parts.removeFirst()
        unreadBytes -= part.bytes
        return part.items
    }

    /// Resumed at once when there is something to take.
    func wait(_ continuation: CheckedContinuation<Void, Never>) {
        guard result == nil, parts.isEmpty else { return continuation.resume() }
        waiter = continuation
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }
}

/// The parts of a result, as they come. Letting go of it before the end
/// cancels the call.
public struct PluginStream: AsyncSequence, Sendable {
    public typealias Element = [JSON]

    final class Hold: Sendable {
        let call: PendingCall
        let connection: PluginConnection

        init(call: PendingCall, connection: PluginConnection) {
            self.call = call
            self.connection = connection
        }

        deinit { connection.giveUp(call) }
    }

    let hold: Hold

    public struct AsyncIterator: AsyncIteratorProtocol {
        let hold: Hold

        public func next() async throws -> [JSON]? {
            try await hold.connection.nextPart(of: hold.call)
        }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(hold: hold) }
}
