import Foundation

/// The socket Claude's hooks report to. Each hook call connects, sends one
/// message (see `AgentEvent.init(message:)`) and is hung up on.
public final class AgentListener: @unchecked Sendable {
    public enum Failure: Error {
        case pathTooLong
        case system(String, Int32)
    }

    public let path: String
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let queue = DispatchQueue(label: "ttyrant.agent-listener")

    /// The most one message may hold. A hook's JSON carries a tool's whole
    /// input, which for a written file is the file.
    private static let limit = 16 << 20

    /// Starts listening at `path`, replacing a socket an earlier run left.
    /// `onEvent` is called off the main thread.
    public init(path: String, onEvent: @escaping @Sendable (AgentEvent) -> Void) throws {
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
                if let event = Self.read(connection) { onEvent(event) }
                close(connection)
            }
        }
        source.setCancelHandler {
            close(descriptor)
            unlink(path)
        }
        source.resume()
    }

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
