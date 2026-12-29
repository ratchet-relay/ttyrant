import CFreeTDS
import Darwin
import Foundation
import Synchronization
import Testing

/// What Vendor/freetds's patch promises and no server is needed for. A newer FreeTDS that
/// brings a new variable or file fails here, or already in Tools/build-freetds.sh.
@Suite(.serialized) struct FreeTDSTests {
    private func listen() throws -> (socket: Int32, port: UInt16) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, size) == 0 && Darwin.listen(listener, 4) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        try #require(bound)
        return (listener, UInt16(bigEndian: address.sin_port))
    }

    /// Fails, as nothing here lets anyone in.
    private func connect(to port: UInt16, _ prepare: (OpaquePointer) -> Void) throws {
        try #require(dbinit() == SUCCEED)
        // Without one, db-lib prints its errors.
        _ = dberrhandle { _, _, _, _, _, _ in INT_CANCEL }
        dbsetlogintime(5)
        let login = try #require(dblogin())
        defer { dbloginfree(login) }
        // Without a user it gives up before it sends a login.
        dbsetlname(login, "someone", DBSETUSER)
        dbsetlname(login, "secret", DBSETPWD)
        prepare(login)
        #expect(tdsdbopen(login, "127.0.0.1:\(port)", 1) == nil)
    }

    /// Connects to a listener of its own, which hangs up, and says whether anyone came.
    private func reachesListener(_ prepare: (OpaquePointer) -> Void = { _ in }) throws -> Bool {
        let (listener, port) = try listen()
        defer { close(listener) }
        let came = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 5000) == 1 else { return }
            close(accept(listener, nil, nil))
            came.signal()
        }

        try connect(to: port) { login in
            // Without a version it tries older ones, and waits for a listener that is gone.
            dbsetlversion(login, BYTE(DBVERSION_74))
            prepare(login)
        }
        return came.wait(timeout: .now() + 5) == .success
    }

    /// `TDSHOST` would replace the server, `TDSDUMP` write all traffic to a file, and
    /// freetds.conf do either and turn off the certificate check.
    @Test func neitherTheEnvironmentNorAFileChangesTheConnection() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("freetds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("freetds.conf")
        // An address nobody has (RFC 5737).
        try "[global]\n\thost = 203.0.113.9\n\tport = 9\n\tdump file = \(folder.path)/dump-by-file\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let variables = [
            "FREETDSCONF": file.path, "TDSHOST": "203.0.113.9", "TDSPORT": "9", "TDSVER": "5.0",
            "TDSDUMP": folder.path + "/dump", "TDSDUMPCONFIG": folder.path + "/dump-config",
        ]
        for (name, value) in variables { setenv(name, value, 1) }
        defer { for name in variables.keys { unsetenv(name) } }

        #expect(try reachesListener())
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["freetds.conf"])
    }

    /// The functions the patch adds are there and take what they are for.
    @Test func theCertificateCheckCanBeSet() throws {
        let reached = try reachesListener { login in
            #expect(dbsetlcafile(login, "/etc/ssl/cert.pem") == SUCCEED)
            #expect(dbsetlcerthost(login, "sql.example.test") == SUCCEED)
        }
        #expect(reached)
        #expect(dbrequestcancel(nil) == FAIL)
    }

    /// A server that has no encryption, or hangs up so that an older protocol is tried, gets no
    /// login when a certificate is to be checked or encryption is required.
    @Test(arguments: [
        (version: DBVERSION_74, encryption: nil, authorities: true),
        (version: DBVERSION_74, encryption: "request", authorities: true),
        (version: DBVERSION_74, encryption: "require", authorities: false),
        // No version: 7.4 is tried, then 5.0.
        (version: nil, encryption: nil, authorities: true),
        (version: nil, encryption: "require", authorities: false),
    ] as [(version: Int32?, encryption: String?, authorities: Bool)])
    func noLoginGoesOutInTheClear(version: Int32?, encryption: String?, authorities: Bool) throws {
        let packets = try packetsSent(hangingUp: version == nil) { login in
            if let version { dbsetlversion(login, BYTE(version)) }
            if let encryption { dbsetlname(login, encryption, DBSETENCRYPTION) }
            if authorities { dbsetlcafile(login, "/etc/ssl/cert.pem") }
        }
        #expect(packets.first == Self.preLogin)
        #expect(!packets.contains(Self.login7) && !packets.contains(Self.login5), "sent \(packets)")
    }

    /// The listener of the test above does see a login where nothing forbids it.
    @Test func aLoginInTheClearIsSeen() throws {
        #expect(try packetsSent(hangingUp: false) { dbsetlversion($0, BYTE(DBVERSION_74)) } == [Self.preLogin, Self.login7])
        #expect(try packetsSent(hangingUp: true) { _ in } == [Self.preLogin, Self.login5])
    }

    private static let preLogin: UInt8 = 0x12, login7: UInt8 = 0x10, login5: UInt8 = 0x02

    /// The kinds of the packets a server gets that answers a pre-login with "no encryption", or
    /// hangs up on it, and hangs up after anything else.
    private func packetsSent(hangingUp: Bool, _ prepare: (OpaquePointer) -> Void) throws -> [UInt8] {
        let (listener, port) = try listen()
        defer { close(listener) }
        let kinds = Mutex<[UInt8]>([]), isOver = Mutex(false), ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { ended.signal() }
            while !isOver.withLock({ $0 }) {
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 20) == 1 else { continue }
                let client = accept(listener, nil, nil)
                defer { close(client) }
                var patience = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
                while true {
                    var header = [UInt8](repeating: 0, count: 8)
                    guard recv(client, &header, 8, MSG_WAITALL) == 8 else { break }
                    var body = [UInt8](repeating: 0, count: max(Int(header[2]) << 8 | Int(header[3]), 8) - 8)
                    _ = recv(client, &body, body.count, MSG_WAITALL)
                    kinds.withLock { $0.append(header[0]) }
                    guard header[0] == Self.preLogin, !hangingUp else { break }
                    // Version 16 at 11, encryption at 17: 2, not supported.
                    let options: [UInt8] = [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 0xff, 16, 0, 0, 0, 0, 0, 2]
                    let answer = [4, 1, 0, UInt8(options.count + 8), 0, 0, 1, 0] + options
                    _ = send(client, answer, answer.count, 0)
                }
            }
        }
        try connect(to: port, prepare)
        isOver.withLock { $0 = true }
        ended.wait()
        return kinds.withLock { $0 }
    }
}
