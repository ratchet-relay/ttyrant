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
        case system(String, Int32)

        public var errorDescription: String? {
            switch self {
            case .pathTooLong: "The path of its socket is too long."
            case .system(let call, let code): "\(String(cString: strerror(code))) (\(call))."
            }
        }
    }

    public let path: String
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let queue = DispatchQueue(label: "ttyrant.agent-listener")

    /// The most one message may hold. A hook's JSON carries a tool's whole
    /// input, which for a written file is the file.
    private static let limit = 16 << 20

    /// Starts listening at `path`, replacing a socket an earlier run left.
    /// `onEvent` is called off the main thread, with the way to answer when
    /// the hook waits for an answer.
    public init(path: String, onEvent: @escaping @Sendable (AgentEvent, AgentReply?) -> Void) throws {
        self.path = path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw Failure.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.system("socket", errno) }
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
        source.setEventHandler {
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else { return }
            DispatchQueue.global(qos: .utility).async {
                guard var event = Self.read(connection) else {
                    close(connection)
                    return
                }
                guard event.name == "PermissionRequest" || event.name == AgentEvent.newsWait else {
                    close(connection)
                    onEvent(event, nil)
                    return
                }
                // The hook may be gone by the time the answer is written.
                var on: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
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

    /// Reads one message: to the end of the JSON, the end of the stream, or
    /// two quiet seconds, whichever comes first.
    private static func read(_ connection: Int32) -> AgentEvent? {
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
            if end == UInt8(ascii: "}"), let event = AgentEvent(message: message) { return event }
        }
        return AgentEvent(message: message)
    }
}
