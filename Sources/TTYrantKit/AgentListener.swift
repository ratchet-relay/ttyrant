import Foundation

/// The answer to a hook that waits for one: what the hook is to print, the
/// JSON Claude reads as its decision. Hanging up with nothing leaves the
/// decision to Claude's own prompt.
public final class AgentReply: @unchecked Sendable {
    public static let allow =
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
    public static let deny =
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user denied this in TTYrant."}}}"#

    private let lock = NSLock()
    private var connection: Int32?

    init(connection: Int32) {
        self.connection = connection
    }

    /// Sends the answer, if any, and hangs up. Only the first call does
    /// anything. Whether all of an answer went out: not when the hook is gone.
    @discardableResult
    public func send(_ text: String?) -> Bool {
        lock.lock()
        let connection = self.connection
        self.connection = nil
        lock.unlock()
        guard let connection else { return false }
        defer { close(connection) }
        if let text {
            let bytes = Array((text + "\n").utf8)
            var sent = 0
            while sent < bytes.count {
                let count = bytes[sent...].withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
                guard count > 0 else { return false }
                sent += count
            }
        }
        return text != nil
    }

    deinit { send(nil) }
}

/// The socket Claude's hooks report to. Each hook call connects and sends one
/// message (see `AgentEvent.init(message:)`). Most are hung up on at once; a
/// `PermissionRequest` and a wait for news are kept on the line for an answer.
public final class AgentListener: @unchecked Sendable {
    public enum Failure: LocalizedError {
        case pathTooLong
        /// Another copy of the app, with this process id, listens there.
        case inUse(pid_t)
        case system(String, Int32)

        public var errorDescription: String? {
            switch self {
            case .pathTooLong: "The path of its socket is too long."
            case .inUse(let process): "Another copy of TTYrant (process \(process)) is listening."
            case .system(let call, let code): "\(String(cString: strerror(code))) (\(call))."
            }
        }
    }

    public let path: String
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let queue = DispatchQueue(label: "ttyrant.agent-listener")
    private let quitting = Flag()

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// The most one message may hold. A hook's JSON carries a tool's whole
    /// input, which for a written file is the file.
    private static let limit = 16 << 20

    /// Starts listening at `path`, replacing a socket an earlier run left.
    /// Throws `Failure.inUse` when another listener still answers there:
    /// taking the path would leave that one deaf.
    /// `onEvent` is called off the main thread, with the way to answer when
    /// the hook waits for an answer; `onShow`, also off it, when a second
    /// copy of the app was started and asks this one to come forward.
    public init(
        path: String, onShow: @escaping @Sendable () -> Void = {},
        onEvent: @escaping @Sendable (AgentEvent, AgentReply?) -> Void
    ) throws {
        self.path = path
        guard var address = Self.address(of: path) else { throw Failure.pathTooLong }
        if let process = Self.process(listeningAt: path) { throw Failure.inUse(process) }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.system("socket", errno) }
        Self.keepFromChildren(descriptor)
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(descriptor)
            throw Failure.system("bind", code)
        }
        // Only the user's own processes may report.
        chmod(path, 0o600)
        // Which file is ours: another instance may later take the path.
        let identity = Self.identity(at: path)
        guard listen(descriptor, 64) == 0 else {
            let code = errno
            close(descriptor)
            throw Failure.system("listen", code)
        }
        self.descriptor = descriptor

        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [quitting] in
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else { return }
            Self.keepFromChildren(connection)
            // Whoever called may be gone by the time an answer is written.
            Self.ignoreBrokenPipe(connection)
            // A queue of its own: the global ones run out of threads under
            // load, and a second copy waits only so long for its answer.
            DispatchQueue(label: "ttyrant.agent-connection", qos: .userInitiated).async {
                var event: AgentEvent
                switch Self.read(connection) {
                case .event(let read): event = read
                case .question(let question):
                    // Answered here, as the main thread is busy during a quit.
                    let isQuitting = quitting.isSet
                    AgentReply(connection: connection).send(isQuitting ? Self.quittingAnswer : Self.runningAnswer)
                    if question == .show, !isQuitting { onShow() }
                    return
                case nil:
                    close(connection)
                    return
                }
                guard event.name == "PermissionRequest" || event.name == AgentEvent.newsWait else {
                    close(connection)
                    onEvent(event, nil)
                    return
                }
                if event.name == "PermissionRequest" { event.requestID = UUID().uuidString }
                onEvent(event, AgentReply(connection: connection))
            }
        }
        source.setCancelHandler {
            close(descriptor)
            // Another instance sharing the state folder may have taken the
            // path since: removing its socket would leave it deaf.
            if let identity, Self.identity(at: path) == identity { unlink(path) }
        }
        source.resume()
    }

    private static func address(of path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// What a second copy of the app asks the running one. Sent after an
    /// empty line, where a hook names its pane: a version that does not know
    /// the question hangs up on it.
    private enum Question: String {
        /// To come to the front, unless it is quitting.
        case show
        /// Only whether it is quitting.
        case look

        var message: Data { Data("\n\(rawValue)".utf8) }

        init?(message: Data) {
            guard message.first == UInt8(ascii: "\n") else { return nil }
            self.init(rawValue: String(decoding: message.dropFirst(), as: UTF8.self))
        }
    }

    private static let runningAnswer = "running"
    private static let quittingAnswer = "quitting"

    /// From here on a second copy that starts is told to wait for this one to end.
    public func willQuit() { quitting.set() }

    /// A copy of the app that stays.
    public struct RunningCopy: Equatable, Sendable {
        public var process: pid_t
        /// Whether it said that it comes to the front. An older version cannot.
        public var showsItself: Bool
    }

    /// Asks the copy of the app that listens at `path` to come to the front.
    /// Nil when there is none, or once it is gone: one that says it is
    /// quitting is given `quitLimit` seconds for that, any other `patience`,
    /// as it may be about to.
    public static func showRunningCopy(
        at path: String, patience: TimeInterval = 2, quitLimit: TimeInterval = 30
    ) -> RunningCopy? {
        let start = Date()
        var limit = patience
        var showsItself = false
        var question = Question.show
        while let (process, answer) = ask(question, at: path) {
            if answer == quittingAnswer { limit = quitLimit }
            if question == .show { showsItself = answer == runningAnswer }
            question = .look
            guard Date().timeIntervalSince(start) < limit else {
                return RunningCopy(process: process, showsItself: showsItself)
            }
            usleep(100_000)
        }
        return nil
    }

    /// The process that answers at the socket at `path`; nil when none does,
    /// also when a crash left the file there.
    static func process(listeningAt path: String) -> pid_t? { ask(nil, at: path)?.process }

    /// A shell that inherits the socket would keep it answering after a crash of the app.
    private static func keepFromChildren(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    private static func ignoreBrokenPipe(_ descriptor: Int32) {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func ask(_ question: Question?, at path: String) -> (process: pid_t, answer: String)? {
        guard var address = address(of: path) else { return nil }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        keepFromChildren(descriptor)
        defer { close(descriptor) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        // Somebody answered, so this is not nil even when the system does not say who.
        var process: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &process, &size)
        // Its app is gone, and a process that app started has inherited the
        // socket: older versions let that happen. Nobody will take the call.
        if process > 0, kill(process, 0) != 0, errno == ESRCH { return nil }
        guard let question else { return (process, "") }

        ignoreBrokenPipe(descriptor)
        // An older version hangs up at once, so only a busy one takes this long.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = question.message.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        shutdown(descriptor, SHUT_WR)
        var answer = Data()
        var buffer = [UInt8](repeating: 0, count: 64)
        while answer.count < buffer.count {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            answer.append(buffer, count: count)
        }
        return (process, String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .newlines))
    }

    /// A file's device and inode, which tell one socket file from another at the same path.
    struct FileIdentity: Equatable {
        var device: dev_t
        var inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    static func identity(at path: String) -> FileIdentity? {
        var info = stat()
        return stat(path, &info) == 0 ? FileIdentity(info) : nil
    }

    /// Whether there is still a file at the path. Without one no hook can
    /// connect, and only a new listener makes it again. Another instance's
    /// socket counts: taking the path back would start a fight over it.
    public var hasSocketFile: Bool { Self.identity(at: path) != nil }

    public func stop() {
        source.cancel()
    }

    deinit {
        source.cancel()
    }

    private enum Message {
        case event(AgentEvent)
        case question(Question)
    }

    /// Reads one message: to the end of the JSON, the end of the stream, or
    /// two quiet seconds, whichever comes first.
    private static func read(_ connection: Int32) -> Message? {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var message = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while message.count < limit {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            message.append(buffer, count: count)
            // The sender may keep its end open, so do not wait for the end
            // of the stream once the JSON has closed.
            let end = message.last { $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: " ") }
            if end == UInt8(ascii: "}"), let event = AgentEvent(message: message) { return .event(event) }
        }
        if let question = Question(message: message) { return .question(question) }
        return AgentEvent(message: message).map(Message.event)
    }
}
