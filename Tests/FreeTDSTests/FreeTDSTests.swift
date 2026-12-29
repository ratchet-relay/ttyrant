import CFreeTDS
import Darwin
import Foundation
import Testing

/// What Vendor/freetds's patch promises and no server is needed for. A newer FreeTDS that
/// brings a new variable or file fails here, or already in Tools/build-freetds.sh.
@Suite(.serialized) struct FreeTDSTests {
    /// Connects to a listener of its own, which hangs up, and says whether anyone came.
    private func reachesListener(_ prepare: (OpaquePointer) -> Void = { _ in }) throws -> Bool {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, size) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        try #require(bound)
        let port = UInt16(bigEndian: address.sin_port)

        let came = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 5000) == 1 else { return }
            close(accept(listener, nil, nil))
            came.signal()
        }

        try #require(dbinit() == SUCCEED)
        // Without one, db-lib prints its errors.
        _ = dberrhandle { _, _, _, _, _, _ in INT_CANCEL }
        dbsetlogintime(5)
        let login = try #require(dblogin())
        defer { dbloginfree(login) }
        // Without a version it tries older ones, and waits for a listener that is gone.
        dbsetlversion(login, BYTE(DBVERSION_74))
        prepare(login)
        #expect(tdsdbopen(login, "127.0.0.1:\(port)", 1) == nil)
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
}
