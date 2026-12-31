import CFreeTDS
import Foundation
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

// In the other suite, so that the two take turns: it changes the environment, and starting a process meanwhile can fail.
extension FreeTDSTests {
    /// The sign-in with an Entra ID token, against a stand-in for Azure: a script checks each
    /// field of it. Whether Azure takes it is tried by hand; see RELEASING.md.
    @Suite(.serialized) struct EntraSignInTests {
        /// Longer than one packet, as the real ones are.
        private static let token = String(repeating: "eyJ0eXAi.OiJKV1Qi-LCJ_", count: 140)

        /// What the server at the end of it said, and the error of the sign-in.
        private func signIn(
            echo: Bool, trusting: Bool = true, host: String = "sql.example.test"
        ) throws -> (server: [String], error: DatabaseError?) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("entra-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let certificate = folder.appendingPathComponent("cert.pem").path, key = folder.appendingPathComponent("key.pem").path
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = [
                "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=sql.example.test",
                "-addext", "subjectAltName=DNS:sql.example.test", "-keyout", key, "-out", certificate,
            ]
            openssl.standardError = FileHandle.nullDevice
            try openssl.run()
            openssl.waitUntilExit()
            try #require(openssl.terminationStatus == 0)

            let server = Process(), said = Pipe()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("entra-server.py").path
            server.arguments = [script, certificate, key, Self.token, echo ? "1" : "0"]
            server.standardOutput = said
            try server.run()
            defer { server.waitUntilExit() }
            var first = Data()
            while first.last != 10, let byte = try said.fileHandleForReading.read(upToCount: 1), !byte.isEmpty { first += byte }
            let port = try #require(UInt16(String(decoding: first, as: UTF8.self).trimmingCharacters(in: .newlines)))

            var values = ["host": host, "auth": "entra", "encrypt": "strict"]
            if trusting { values["ca-file"] = certificate }
            var settings = ConnectionSettings(values)
            // The way a tunnel goes: to 127.0.0.1, with the certificate for the host.
            settings["ssh-host"] = "gate.example.test"
            let plan = try SSHTunnelPlan(settings, defaultPort: 1433)
            settings.tunnel = SSHTunnelLease(port: port, output: SSHOutput(), plan: plan) {}
            let endpoint = try SQLServerEndpoint(settings)
            var error: DatabaseError?
            do {
                dbclose(try endpoint.open(token: Self.token))
            } catch let refused as DatabaseError { error = refused }
            let rest = try said.fileHandleForReading.readToEnd() ?? Data()
            return (String(decoding: rest, as: UTF8.self).split(separator: "\n").map(String.init), error)
        }

        @Test(arguments: [false, true]) func theTokenArrivesWhole(echo: Bool) throws {
            let (server, error) = try signIn(echo: echo)
            #expect(server.last == "done" && server.count == 12, "\(server)")
            #expect(!server.contains { $0.hasPrefix("FAIL") }, "\(server)")
            #expect(error?.code == "18456" && error?.hint?.contains("az command") == true, "\(String(describing: error))")
        }

        @Test func noTokenGoesToAServerThatIsNotTheRightOne() throws {
            let unknown = try signIn(echo: false, trusting: false)
            #expect(unknown.server.last == "refused" && !unknown.server.contains { $0.contains("login") }, "\(unknown.server)")
            #expect(unknown.error?.message.contains("certificate") == true, "\(String(describing: unknown.error))")
            let other = try signIn(echo: false, host: "other.example.test")
            #expect(other.server.last == "refused" && !other.server.contains { $0.contains("login") }, "\(other.server)")
            #expect(other.error?.message.contains("another host") == true, "\(String(describing: other.error))")
        }
    }
}
