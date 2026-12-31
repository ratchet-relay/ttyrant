import CFreeTDS
import Darwin
import Foundation
import Synchronization
import Testing

@testable import SQLServerDriver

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
        // The library prints its errors without the driver's handlers.
        SQLServerConnection.libraryReady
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

    /// A token signs in as the user on any server, so without a certificate to check nothing is sent at all,
    /// and without encryption not the login.
    @Test(arguments: [
        (version: DBVERSION_74, encryption: "require", authorities: false, sent: []),
        // Strict takes the system's authorities by itself, and starts with TLS: 0x16 is its first byte.
        (version: DBVERSION_74, encryption: "strict", authorities: false, sent: [0x16]),
        (version: DBVERSION_74, encryption: "request", authorities: false, sent: []),
        (version: DBVERSION_73, encryption: "require", authorities: true, sent: []),
        (version: DBVERSION_74, encryption: "request", authorities: true, sent: [preLogin]),
    ] as [(version: Int32, encryption: String, authorities: Bool, sent: [UInt8])])
    func noTokenGoesOutUnprotected(version: Int32, encryption: String, authorities: Bool, sent: [UInt8]) throws {
        let packets = try packetsSent(hangingUp: false) { login in
            dbsetlversion(login, BYTE(version))
            dbsetlname(login, encryption, DBSETENCRYPTION)
            if authorities { dbsetlcafile(login, "/etc/ssl/cert.pem") }
            #expect(dbsetlaccesstoken(login, "a.b.c") == SUCCEED)
        }
        #expect(packets == sent)
    }

    /// The listener of the test above does see a login where nothing forbids it.
    @Test func aLoginInTheClearIsSeen() throws {
        #expect(try packetsSent(hangingUp: false) { dbsetlversion($0, BYTE(DBVERSION_74)) } == [Self.preLogin, Self.login7])
        #expect(try packetsSent(hangingUp: true) { _ in } == [Self.preLogin, Self.login5])
    }

    /// A cancel while a batch is being sent waits for the send, and the send for the server, with
    /// its time limit and without keeping a processor busy.
    @Test func aCancelDuringALongSendKeepsTheTimeLimit() throws {
        let (listener, port) = try listen()
        defer { close(listener) }
        let isOver = DispatchSemaphore(value: 0), hungUp = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { hungUp.signal() }
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 5000) == 1 else { return }
            let client = accept(listener, nil, nil)
            defer { close(client) }
            while let kind = Self.readPacket(client) {
                if kind == Self.preLogin { Self.sendAnswer(Self.noEncryption, to: client) }
                if kind == Self.login7 {
                    Self.sendAnswer(Self.accepted, to: client)
                    break
                }
            }
            // Reads nothing of the batch.
            _ = isOver.wait(timeout: .now() + 4)
        }

        SQLServerConnection.libraryReady
        let login = try #require(dblogin())
        defer { dbloginfree(login) }
        dbsetlname(login, "someone", DBSETUSER)
        dbsetlname(login, "secret", DBSETPWD)
        dbsetlversion(login, BYTE(DBVERSION_74))
        let connection = try #require(tdsdbopen(login, "127.0.0.1:\(port)", 1))
        // For this connection only.
        #expect(dbsetopt(connection, DBSETTIME, "1", 1) == SUCCEED)
        // More than the network holds, and little enough that sending it is not what keeps the processor busy.
        dbcmd(connection, String(repeating: " ", count: 5_000_000))

        nonisolated(unsafe) let canceled = connection
        let hasCanceled = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            usleep(200_000)
            dbrequestcancel(canceled)
            hasCanceled.signal()
        }
        let start = ContinuousClock.now, busy = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        #expect(dbsqlsend(connection) == FAIL)
        #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - busy < 500_000_000)
        #expect(ContinuousClock.now - start < .seconds(3))
        hasCanceled.wait()
        dbclose(connection)
        isOver.signal()
        hungUp.wait()
    }

    private static let preLogin: UInt8 = 0x12, login7: UInt8 = 0x10, login5: UInt8 = 0x02, attention: UInt8 = 0x06
    /// The answer to a pre-login: version 16 at 11, encryption at 17: 2, not supported.
    private static let noEncryption: [UInt8] = [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 0xff, 16, 0, 0, 0, 0, 0, 2]

    /// The login is accepted, by version 7.4 of nobody in particular; done.
    private static let accepted: [UInt8] =
        [0xad, 12, 0, 1, 0x74, 0, 0, 4, 1, 0x78, 0, 16, 0, 0, 0, 0xfd] + [UInt8](repeating: 0, count: 12)

    /// Two rows of a number, a text and a time with an offset, an error, and a row count.
    private static let answer: [UInt8] = {
        func text(_ text: String) -> [UInt8] { text.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] } }
        let plain: [UInt8] = [0, 0, 0, 0, 1, 0]
        var answer: [UInt8] = [0x81, 3, 0] + plain + [0x38, 1] + text("a")
        answer += plain + [0xe7, 100, 0, 9, 4, 0xd0, 0, 0x34, 1] + text("b") + plain + [0x2b, 7, 1] + text("c")
        for number in 1...2 as ClosedRange<UInt8> {
            answer += [0xd1, number, 0, 0, 0, 10, 0] + text("hello") + [10, 7, 6, 5, 4, 3, 0x5b, 0x95, 0x0a, 120, 0]
        }
        let error: [UInt8] = [0xb6, 0x1f, 0, 0, 1, 16, 4, 0] + text("oops") + [1] + text("s") + [1] + text("p") + [3, 0, 0, 0]
        answer += [0xaa, UInt8(error.count), 0] + error
        return answer + [0xfd, 0x10, 0, 0xc1, 0, 2, 0, 0, 0, 0, 0, 0, 0]
    }()

    /// Where in the answer a statement fails with nothing said, and what tells: `dbsqlok`, `dbresults` or `dbnextrow`.
    enum Failure: CaseIterable { case first, later, beforeRows, beforeRowsInProcedure, afterRows, none }

    @Test(arguments: Failure.allCases) func aFailureWithoutAMessageIsSeen(_ failure: Failure) throws {
        let (listener, port) = try listen()
        let ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { ended.signal() }
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 5000) == 1 else { return }
            let client = accept(listener, nil, nil)
            defer { close(client) }
            while let kind = Self.readPacket(client) {
                if kind == Self.preLogin { Self.sendAnswer(Self.noEncryption, to: client); continue }
                if kind == Self.login7 { Self.sendAnswer(Self.accepted, to: client); continue }
                func done(_ status: UInt8) -> [UInt8] { [0xfd, status, 0, 0xc1, 0] + [UInt8](repeating: 0, count: 8) }
                // One number, in two rows.
                let columns: [UInt8] = [0x81, 1, 0, 0, 0, 0, 0, 1, 0, 0x38, 1, 0x61, 0]
                let rows = columns + [0xd1, 1, 0, 0, 0, 0xd1, 2, 0, 0, 0]
                let answer = switch failure {
                case .first: done(2)
                case .later: done(1) + done(2)
                case .beforeRows: columns + done(2)
                // Its DONEINPROC says so, and the procedure itself ends well.
                case .beforeRowsInProcedure: columns + [0xff] + done(3).dropFirst() + done(0)
                case .afterRows: rows + done(2)
                case .none: rows + done(0x10)
                }
                Self.sendAnswer(answer, to: client)
                break
            }
        }
        SQLServerConnection.libraryReady
        let login = try #require(dblogin())
        defer { dbloginfree(login) }
        dbsetlname(login, "someone", DBSETUSER)
        dbsetlname(login, "UTF-8", DBSETCHARSET)
        dbsetlversion(login, BYTE(DBVERSION_74))
        let connection = try #require(tdsdbopen(login, "127.0.0.1:\(port)", 1))
        dbcmd(connection, "select 1")
        #expect(dbsqlsend(connection) == SUCCEED)
        let first = dbsqlok(connection)
        var codes: [RETCODE] = [], rows = 0, end: STATUS = NO_MORE_ROWS
        while codes.count < 5, codes.last != NO_MORE_RESULTS, codes.last != FAIL {
            codes.append(dbresults(connection))
            guard codes.last == SUCCEED, dbnumcols(connection) > 0 else { continue }
            repeat { end = dbnextrow(connection); rows += end == REG_ROW ? 1 : 0 } while end == REG_ROW
        }
        #expect((first == FAIL) == (failure == .first), "\(first)")
        #expect((codes.last == FAIL) == [.later, .beforeRows, .beforeRowsInProcedure].contains(failure), "\(codes)")
        #expect((end == FAIL) == (failure == .afterRows), "\(end)")
        #expect(rows == (failure == .afterRows || failure == .none ? 2 : 0))
        dbclose(connection)
        ended.wait()
        close(listener)
    }

    /// How a batch ends that was asked to stop.
    /// `failed` is the same for a batch that failed by itself and for one that was stopped after an error.
    enum End: CaseIterable { case stopped, stoppedAfterRows, finished, failed }

    /// After a stop the answer is still read, and it says whether the stop came in time.
    @Test(arguments: End.allCases) func aStopThatCameTooLateIsKnown(_ way: End) throws {
        let (listener, port) = try listen()
        defer { close(listener) }
        let ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { ended.signal() }
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 5000) == 1 else { return }
            let client = accept(listener, nil, nil)
            defer { close(client) }
            while let kind = Self.readPacket(client) {
                if kind == Self.preLogin { Self.sendAnswer(Self.noEncryption, to: client); continue }
                if kind == Self.login7 { Self.sendAnswer(Self.accepted, to: client); continue }
                // The batch gets no answer before the stop.
                guard kind == Self.attention else { continue }
                func done(_ status: UInt8) -> [UInt8] { [0xfd, status, 0, 0xc1, 0] + [UInt8](repeating: 0, count: 8) }
                let answer: [UInt8] = switch way {
                case .stopped: done(2)
                case .stoppedAfterRows: Array(Self.answer.dropLast(13)) + done(1) + done(2)
                case .finished: Self.answer
                case .failed: Array(Self.answer.dropLast(13)) + done(2)
                }
                Self.sendAnswer(answer, to: client)
                Self.sendAnswer(done(0x20), to: client)
                break
            }
        }
        SQLServerConnection.libraryReady
        let login = try #require(dblogin())
        defer { dbloginfree(login) }
        dbsetlname(login, "someone", DBSETUSER)
        dbsetlname(login, "UTF-8", DBSETCHARSET)
        dbsetlversion(login, BYTE(DBVERSION_74))
        let connection = try #require(tdsdbopen(login, "127.0.0.1:\(port)", 1))
        dbcmd(connection, "select 1")
        #expect(dbsqlsend(connection) == SUCCEED)
        #expect(dbrequestcancel(connection) == SUCCEED)
        dbsqlok(connection)
        var rows = 0
        while dbresults(connection) == SUCCEED {
            while dbnumcols(connection) > 0, dbnextrow(connection) == REG_ROW { rows += 1 }
        }
        #expect(rows == (way == .stopped ? 0 : 2))
        #expect((dbendedbyitself(connection) != 0) == (way == .finished))
        #expect(dbdead(connection) == 0)
        dbclose(connection)
        ended.wait()
    }

    /// Answers to a query that are damaged or end too soon neither hang nor crash the reader.
    /// The first, which is whole, is read as it is.
    @Test func aDamagedAnswerComesToAnEnd() throws {
        let sessions = 1500
        let (listener, port) = try listen()
        let ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { ended.signal() }
            // The same damage every time.
            var state: UInt64 = 671
            func random(_ limit: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(limit))
            }
            for session in 0..<sessions {
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 10_000) == 1 else { return }
                let client = accept(listener, nil, nil)
                defer { close(client) }
                while let kind = Self.readPacket(client) {
                    if kind == Self.preLogin { Self.sendAnswer(Self.noEncryption, to: client) }
                    if kind == Self.login7 { Self.sendAnswer(Self.accepted, to: client) }
                    guard kind != Self.preLogin, kind != Self.login7 else { continue }
                    var answer = Self.answer
                    if session > 0 {
                        for _ in 0...random(4) { answer[random(answer.count)] = UInt8(random(256)) }
                        if random(4) == 0 { answer.removeLast(random(answer.count)) }
                    }
                    Self.sendAnswer(answer, to: client)
                    break
                }
            }
        }

        SQLServerConnection.libraryReady
        let start = ContinuousClock.now
        for session in 0..<sessions {
            let login = try #require(dblogin())
            defer { dbloginfree(login) }
            dbsetlname(login, "someone", DBSETUSER)
            dbsetlname(login, "secret", DBSETPWD)
            dbsetlname(login, "UTF-8", DBSETCHARSET)
            dbsetlversion(login, BYTE(DBVERSION_74))
            let connection = try #require(tdsdbopen(login, "127.0.0.1:\(port)", 1))
            defer { dbclose(connection) }
            dbcmd(connection, "select 1")
            dbsqlexec(connection)
            var rows: [[String]] = [], results = 0
            while results < 1000, dbresults(connection) == SUCCEED {
                results += 1
                while rows.count < 100_000, dbnextrow(connection) == REG_ROW {
                    guard dbnumcols(connection) > 0 else { continue }
                    rows.append((1...dbnumcols(connection)).map { column in
                        guard let data = dbdata(connection, column) else { return "NULL" }
                        return SQLServerValue.text(dbcoltype(connection, column), data, dbdatlen(connection, column), connection)
                    })
                }
            }
            #expect(results < 1000 && rows.count < 100_000)
            if session == 0 { #expect(rows.count == 2 && rows.first?.prefix(2) == ["1", "hello"], "\(rows)") }
        }
        #expect(ContinuousClock.now - start < .seconds(60))
        close(listener)
        ended.wait()
    }

    /// Reads one packet and says its kind; nil when the client is gone.
    private static func readPacket(_ client: Int32) -> UInt8? {
        var header = [UInt8](repeating: 0, count: 8)
        guard recv(client, &header, 8, MSG_WAITALL) == 8 else { return nil }
        var body = [UInt8](repeating: 0, count: max(Int(header[2]) << 8 | Int(header[3]), 8) - 8)
        // A stop has none, and on Linux this would wait for more to come.
        if !body.isEmpty { _ = recv(client, &body, body.count, MSG_WAITALL) }
        return header[0]
    }

    private static func sendAnswer(_ body: [UInt8], to client: Int32) {
        let answer = [4, 1, 0, UInt8(body.count + 8), 0, 0, 1, 0] + body
        _ = send(client, answer, answer.count, 0)
    }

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
                while let kind = Self.readPacket(client) {
                    kinds.withLock { $0.append(kind) }
                    guard kind == Self.preLogin, !hangingUp else { break }
                    Self.sendAnswer(Self.noEncryption, to: client)
                }
            }
        }
        try connect(to: port, prepare)
        isOver.withLock { $0 = true }
        ended.wait()
        return kinds.withLock { $0 }
    }
}
