import Darwin
import Foundation

/// Takes the browser's way back from a sign-in: listens on 127.0.0.1, on a
/// port the system picks, until one valid answer has come.
///
/// Any page or program on this Mac can reach it, so whatever does not carry
/// this sign-in's `state` is turned away and changes nothing.
final class AnswerListener: @unchecked Sendable {
    enum Answer: Equatable, Sendable {
        case code(String)
        /// What GitHub gave as the reason, such as `access_denied`.
        case refused(String)
    }

    static let path = "/callback"
    private static let mostConnections = 32
    private static let longestRequest = 16 * 1024

    let port: UInt16
    var address: String { "http://127.0.0.1:\(port)\(Self.path)" }

    private let state: String
    // Everything below is touched only on the queue.
    private let queue = DispatchQueue(label: "com.ttyrant.accounts.answer")
    private var arrivals: (any DispatchSourceRead)?
    private var connections: [Int32: Connection] = [:]
    private var outcome: Result<Answer, AccountError>?
    private var waiting: CheckedContinuation<Answer, any Error>?

    private struct Connection {
        var source: any DispatchSourceRead
        var request = Data()
    }

    init(state: String) throws {
        self.state = state
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw AccountError.cannotListen }
        var place = sockaddr_in()
        place.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        place.sin_family = sa_family_t(AF_INET)
        place.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, size) == 0 && listen(socket, 16) == 0 && getsockname(socket, $0, &size) == 0
            }
        }
        guard isListening else {
            close(socket)
            throw AccountError.cannotListen
        }
        port = UInt16(bigEndian: place.sin_port)
        Self.prepare(socket)
        let arrivals = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        arrivals.setEventHandler { [weak self] in self?.accept(on: socket) }
        arrivals.setCancelHandler { close(socket) }
        self.arrivals = arrivals
        arrivals.activate()
    }

    deinit {
        arrivals?.cancel()
        for connection in connections.values { connection.source.cancel() }
    }

    /// Waits for the answer. Whatever comes of it, the port is closed after.
    func answer(within limit: TimeInterval) async throws -> Answer {
        queue.asyncAfter(deadline: .now() + limit) { [weak self] in self?.finish(.failure(.timedOut)) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let outcome = self.outcome {
                        continuation.resume(with: outcome.mapError { $0 as any Error })
                    } else {
                        self.waiting = continuation
                    }
                }
            }
        } onCancel: {
            stop()
        }
    }

    func stop() {
        queue.async { self.finish(.failure(.canceled)) }
    }

    private func finish(_ outcome: Result<Answer, AccountError>) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        arrivals?.cancel()
        arrivals = nil
        for connection in connections.values { connection.source.cancel() }
        connections = [:]
        waiting?.resume(with: outcome.mapError { $0 as any Error })
        waiting = nil
    }

    // MARK: Connections

    private static func prepare(_ socket: Int32) {
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
        // A browser that hangs up must not end the app.
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private func accept(on socket: Int32) {
        let connection = Darwin.accept(socket, nil, nil)
        guard connection >= 0 else { return }
        // Browsers open some ahead that they never use, so several are held at once.
        guard connections.count < Self.mostConnections else {
            close(connection)
            return
        }
        Self.prepare(connection)
        let source = DispatchSource.makeReadSource(fileDescriptor: connection, queue: queue)
        source.setEventHandler { [weak self] in self?.read(connection) }
        source.setCancelHandler { close(connection) }
        connections[connection] = Connection(source: source)
        source.activate()
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak source] in
            // The number may be another connection's by now.
            guard let self, let source, self.connections[connection]?.source === source else { return }
            self.drop(connection)
        }
    }

    private func drop(_ connection: Int32) {
        connections.removeValue(forKey: connection)?.source.cancel()
    }

    private func read(_ connection: Int32) {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(connection, &bytes, bytes.count)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0, connections[connection] != nil else { return drop(connection) }
        connections[connection]?.request.append(contentsOf: bytes[..<count])
        guard let request = connections[connection]?.request, request.count <= Self.longestRequest else {
            return drop(connection)
        }
        // To the end of the headers: hanging up on unread bytes can cost the browser our page.
        guard request.range(of: Data("\r\n\r\n".utf8)) != nil else { return }
        let answer = Self.answer(in: request, state: state)
        let page: Page =
            switch answer {
            case .code: .approved
            case .refused: .refused
            case nil: .unknown
            }
        let reply = page.reply
        // Fits the socket's buffer, which nothing was written to before.
        _ = reply.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
        drop(connection)
        if let answer { finish(.success(answer)) }
    }

    /// Nil when it is not the answer to this sign-in.
    static func answer(in request: Data, state: String) -> Answer? {
        guard let end = request.firstRange(of: Data("\r\n".utf8)) else { return nil }
        let words = String(decoding: request[..<end.lowerBound], as: UTF8.self).split(separator: " ")
        guard words.count == 3, words[0] == "GET", words[1].hasPrefix("/"),
            let parts = URLComponents(string: "http://127.0.0.1\(words[1])"), parts.path == path
        else { return nil }
        /// Nil also when it is there twice.
        func value(_ name: String) -> String? {
            let found = (parts.queryItems ?? []).filter { $0.name == name }
            return found.count == 1 ? found[0].value : nil
        }
        guard value("state") == state else { return nil }
        if let code = value("code"), !code.isEmpty { return .code(code) }
        return value("error").map(Answer.refused)
    }

    private enum Page {
        case approved, refused, unknown

        /// Says nothing that came in with the request.
        var reply: Data {
            let (status, text) =
                switch self {
                case .approved: ("200 OK", "GitHub has answered. You can close this tab and go back to TTYrant.")
                case .refused: ("200 OK", "TTYrant was not signed in. You can close this tab and go back to TTYrant.")
                case .unknown: ("404 Not Found", "There is nothing here.")
                }
            let body = """
                <!doctype html><html lang="en"><meta charset="utf-8"><title>TTYrant</title>\
                <style>:root{color-scheme:light dark}body{font:17px system-ui;margin:20vh auto;max-width:30em;text-align:center}</style>\
                <p>\(text)</p></html>
                """
            return Data(
                """
                HTTP/1.1 \(status)\r
                Content-Type: text/html; charset=utf-8\r
                Content-Length: \(body.utf8.count)\r
                Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r
                Referrer-Policy: no-referrer\r
                Cache-Control: no-store\r
                Connection: close\r
                \r
                \(body)
                """.utf8)
        }
    }
}
