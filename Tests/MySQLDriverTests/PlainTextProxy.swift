import Darwin
import Foundation

/// Stands between the driver and a server, takes the offer of TLS out of the
/// server's greeting, as a server without TLS or someone on the way would,
/// and keeps what the driver sends. For one connection.
final class PlainTextProxy: @unchecked Sendable {
    private let listener: Int32
    private let serverPort: UInt16
    let port: UInt16
    private let lock = NSLock()
    private var bytes = Data()
    private let finished = DispatchSemaphore(value: 0)

    init?(to serverPort: UInt16) {
        self.serverPort = serverPort
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var address = Self.address(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        guard listener >= 0, bound else { return nil }
        Thread.detachNewThread { [self] in serve() }
    }

    /// What the driver sent, once its connection is over.
    func sent() -> Data {
        _ = finished.wait(timeout: .now() + 10)
        return lock.withLock { bytes }
    }

    private static func address(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private func serve() {
        defer { finished.signal() }
        let client = accept(listener, nil, nil)
        close(listener)
        let server = socket(AF_INET, SOCK_STREAM, 0)
        var address = Self.address(port: serverPort)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        defer {
            close(client)
            close(server)
        }
        var one: Int32 = 1
        for end in [client, server] { setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        guard client >= 0, connected, var greeting = read(server) else { return }
        Self.hideTLS(in: &greeting)
        write(greeting, to: client)

        let answers = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            while let data = read(server) { write(data, to: client) }
            shutdown(client, SHUT_WR)
            answers.signal()
        }
        while let data = read(client) {
            lock.withLock { bytes += data }
            write(data, to: server)
        }
        shutdown(server, SHUT_WR)
        answers.wait()
    }

    /// The greeting: 4 bytes of header, the protocol's version, the server's
    /// up to a zero, 4 bytes of thread id, 8 of salt, a zero, then the low
    /// half of what the server can do, where bit 11 is TLS.
    private static func hideTLS(in greeting: inout Data) {
        guard let zero = greeting[5...].firstIndex(of: 0), zero + 15 < greeting.count else { return }
        greeting[zero + 15] &= ~0x08
    }

    private func read(_ end: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(end, &buffer, buffer.count)
        return count > 0 ? Data(buffer[..<count]) : nil
    }

    private func write(_ data: Data, to end: Int32) {
        data.withUnsafeBytes { all in
            var rest = all[...]
            while !rest.isEmpty {
                let count = Darwin.write(end, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                guard count > 0 else { return }
                rest = rest.dropFirst(count)
            }
        }
    }
}
