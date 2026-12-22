import Foundation
import os
import Testing

@testable import DatabaseDriver

/// The Mac's own `sshd`, run by this user on a port of its own, which lets in
/// the keys made for the run. It takes no passwords: that needs root.
private final class SSHServer: Sendable {
    static let shared = SSHServer()

    let folder: String
    let port = "52922"
    static let passphrase = "open  sesame "

    private init?() {
        folder = NSTemporaryDirectory() + "ttyrant-sshd-\(getpid())"
        try? FileManager.default.removeItem(atPath: folder)
        guard (try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)) != nil
        else { return nil }
        for (name, passphrase) in [("host", ""), ("locked", Self.passphrase), ("plain", "")] {
            guard run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", passphrase, "-f", "\(folder)/\(name)"]) == 0
            else { return nil }
        }
        func text(_ name: String) -> String { (try? String(contentsOfFile: "\(folder)/\(name)", encoding: .utf8)) ?? "" }
        let hostKey = text("host.pub")
        let files = [
            "keys": text("locked.pub") + text("plain.pub"),
            "known": "[127.0.0.1]:\(port) \(hostKey)",
            "changed": "[127.0.0.1]:\(port) \(text("plain.pub"))",
            "sshd_config": """
                Port \(port)
                ListenAddress 127.0.0.1
                HostKey \(folder)/host
                AuthorizedKeysFile \(folder)/keys
                StrictModes no
                UsePAM no
                PidFile none

                """,
            // `beyond` is reached through `jump`, which has a key of its own.
            "config": """
                Host jump
                    HostName 127.0.0.1
                    Port \(port)
                    IdentityFile \(folder)/plain
                Host beyond
                    HostName 127.0.0.1
                    ProxyJump jump
                Host busy
                    HostName 127.0.0.1
                    ExitOnForwardFailure yes
                    LocalForward 127.0.0.1:\(port) 127.0.0.1:9
                Host *
                    IdentityAgent none
                    UserKnownHostsFile \(folder)/known
                    GlobalKnownHostsFile /dev/null

                """,
        ]
        for (name, contents) in files {
            guard (try? contents.write(toFile: "\(folder)/\(name)", atomically: true, encoding: .utf8)) != nil
            else { return nil }
        }
        // Newer ones shut out an address after failures, which some tests are
        // about; older ones do not know the setting.
        let config = folder + "/sshd_config"
        let lenient = (files["sshd_config"] ?? "") + "PerSourcePenalties no\n"
        try? lenient.write(toFile: config + ".lenient", atomically: true, encoding: .utf8)
        let isKnown = run("/usr/sbin/sshd", ["-t", "-f", config + ".lenient"]) == 0
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-e", "-f", isKnown ? config + ".lenient" : config]
        server.standardError = FileHandle.nullDevice
        guard (try? server.run()) != nil else { return nil }
        sshd = server
        sshdFolder = folder
        atexit {
            sshd?.terminate()
            if let sshdFolder { try? FileManager.default.removeItem(atPath: sshdFolder) }
        }
        for _ in 0..<50 {
            if run("/usr/bin/nc", ["-z", "127.0.0.1", port]) == 0 { return }
            usleep(100_000)
        }
        return nil
    }

    func tunnels(linger: TimeInterval = 0, known: String = "known") -> SSHTunnels {
        SSHTunnels(
            linger: linger,
            extraArguments: ["-F", folder + "/config", "-o", "UserKnownHostsFile=\(folder)/\(known)"])
    }

    /// To this very sshd, whose greeting shows that the tunnel leads somewhere.
    func plan(_ changes: [String: String] = [:]) throws -> SSHTunnelPlan {
        var settings = ConnectionSettings([
            "host": "127.0.0.1", "port": port, "use-ssh": "true", "ssh-host": "127.0.0.1", "ssh-port": port,
            "ssh-auth": "key", "ssh-key": folder + "/locked", "ssh-passphrase": Self.passphrase,
        ])
        settings.values.merge(changes) { $1 }
        return try SSHTunnelPlan(settings, defaultPort: nil)
    }
}

/// For the exit handler, which can hold nothing itself.
nonisolated(unsafe) private var sshd: Process?
nonisolated(unsafe) private var sshdFolder: String?

@discardableResult
private func run(_ tool: String, _ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}

/// Whether any ssh, or the script around it, still serves a port.
private func isServed(_ port: UInt16) -> Bool { run("/usr/bin/pgrep", ["-f", "127.0.0.1:\(port):"]) == 0 }

private func becomes(_ wanted: Bool, _ check: () -> Bool) async throws -> Bool {
    for _ in 0..<50 {
        if check() == wanted { return true }
        try await Task.sleep(for: .milliseconds(100))
    }
    return false
}

/// The first bytes the server at the end of the tunnel sends.
private func greeting(_ port: UInt16) -> String {
    let line = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(line) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(line, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    let isConnected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(line, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard isConnected else { return "" }
    var bytes = [UInt8](repeating: 0, count: 64)
    let count = recv(line, &bytes, bytes.count, 0)
    return String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self)
}

@Suite struct SSHTunnelTests {
    private let server: SSHServer

    init() throws { server = try #require(SSHServer.shared, "the Mac's sshd did not start") }

    @Test func oneIsSharedAndLeavesNothingBehind() async throws {
        let tunnels = server.tunnels()
        var first: SSHTunnelLease? = try await tunnels.tunnel(server.plan())
        var second: SSHTunnelLease? = try await tunnels.tunnel(server.plan())
        let port = try #require(first?.port)
        #expect(second?.port == port)
        #expect(greeting(port).hasPrefix("SSH-2.0"))
        first = nil
        try await Task.sleep(for: .milliseconds(300))
        #expect(second != nil && greeting(port).hasPrefix("SSH-2.0"))
        second = nil
        #expect(try await becomes(false) { isServed(port) })
    }

    @Test func oneThatDroppedIsOpenedAgain() async throws {
        let tunnels = server.tunnels()
        let first = try await tunnels.tunnel(server.plan())
        run("/usr/bin/pkill", ["-f", "^/usr/bin/ssh .*127.0.0.1:\(first.port):"])
        #expect(try await becomes(false) { isServed(first.port) })
        try await Task.sleep(for: .milliseconds(500))
        let second = try await tunnels.tunnel(server.plan())
        #expect(second.port != first.port && greeting(second.port).hasPrefix("SSH-2.0"))
    }

    /// The passphrase is for the last host's key; the jump host's ssh asks
    /// with the same program and is not given it.
    @Test func theUsersConfigCounts() async throws {
        let tunnels = server.tunnels()
        let beyond = try await tunnels.tunnel(server.plan(["ssh-host": "beyond"]))
        #expect(greeting(beyond.port).hasPrefix("SSH-2.0"))
        let alias = try await tunnels.tunnel(server.plan(["ssh-host": "jump", "ssh-port": "", "ssh-auth": "agent"]))
        #expect(greeting(alias.port).hasPrefix("SSH-2.0"))
        // A forward of the user's own on a port in use does not stop ours.
        let busy = try await tunnels.tunnel(server.plan(["ssh-host": "busy"]))
        #expect(greeting(busy.port).hasPrefix("SSH-2.0"))
    }

    @Test func failuresSayWhatToDo() async throws {
        func failure(_ changes: [String: String], known: String = "known") async throws -> DatabaseError? {
            let plan = try server.plan(changes)
            return await #expect(throws: DatabaseError.self) { _ = try await server.tunnels(known: known).tunnel(plan) }
        }
        let locked = try await failure(["ssh-passphrase": "wrong"])
        #expect(locked?.message.contains("Permission denied") == true)
        #expect(locked?.hint?.contains("passphrase") == true)
        let unknown = try await failure(["ssh-user": "me"], known: "none")
        #expect(unknown?.message == "The SSH server 127.0.0.1 is not one this Mac knows yet.")
        #expect(unknown?.hint?.contains("`ssh -p \(server.port) me@127.0.0.1`") == true)
        let changed = try await failure([:], known: "changed")
        #expect(changed?.message.contains("does not have the host key it had before") == true)
        let nobody = try await failure(["ssh-port": "1"])
        #expect(nobody?.message.contains("Connection refused") == true)
    }

    @Test func aDatabaseTheServerCannotReachIsNamed() async throws {
        let lease = try await server.tunnels().tunnel(server.plan(["host": "localhost", "port": "1"]))
        let before = lease.saidSoFar
        #expect(greeting(lease.port).isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        let error = lease.whyUnreachable(since: before)
        #expect(error?.message.hasPrefix("The SSH server 127.0.0.1 could not reach localhost:1: ") == true)
    }

    /// What ssh asks, and who gets an answer.
    @Test func onlyOurOwnSSHIsToldTheSecret() throws {
        func answer(_ auth: String, _ question: String, isOurs: Bool = true) throws -> String {
            let folder = try SSHTunnel.makeFolder()
            defer { try? FileManager.default.removeItem(atPath: folder) }
            try " s3cret \n".write(toFile: folder + "/secret", atomically: true, encoding: .utf8)
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            // The colon keeps the shell from becoming the script: it is the parent here, as ssh is.
            process.arguments = [
                "-c", "export TTYRANT_SSH_PID=\(isOurs ? "$$" : "1") TTYRANT_SSH_AUTH=\(auth); \"$0\" \"$1\"; :",
                folder + "/answers", question,
            ]
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self)
        }
        #expect(try answer("password", "me@db's password: ") == " s3cret \n")
        #expect(try answer("password", "(me@db) Password: ") == " s3cret \n")
        #expect(try answer("password", "(me@db) Verification code: ") == "")
        #expect(try answer("password", "me@jump's password: ", isOurs: false) == "")
        #expect(try answer("key", "Enter passphrase for key '/k': ") == " s3cret \n")
        #expect(try answer("key", "(me@db) Your passphrase: ") == "")
    }

    /// ssh writes the key down itself, so it is asked about once.
    @Test func anUnknownServerIsTrustedOnlyWhenTheUserSaysSo() async throws {
        let known = "known-\(UUID().uuidString)"
        let questions = OSAllocatedUnfairLock(initialState: [String]())
        func tunnels(trusting: Bool) -> SSHTunnels {
            let tunnels = server.tunnels(known: known)
            tunnels.setTrust { question in
                questions.withLock { $0.append(question) }
                return trusting
            }
            return tunnels
        }
        let plan = try server.plan()
        let error = await #expect(throws: DatabaseError.self) { _ = try await tunnels(trusting: false).tunnel(plan) }
        #expect(error?.message == "The SSH server was not trusted, so the tunnel was not opened.")
        for _ in 0..<2 {
            let lease = try await tunnels(trusting: true).tunnel(plan)
            #expect(greeting(lease.port).hasPrefix("SSH-2.0"))
        }
        let asked = questions.withLock { $0 }
        #expect(asked.count == 2 && asked.allSatisfy { $0.contains("SHA256:") })
        // A key that changed is refused without a question.
        let changed = server.tunnels(known: "changed")
        changed.setTrust { _ in
            Issue.record("asked about a changed key")
            return true
        }
        await #expect(throws: DatabaseError.self) { _ = try await changed.tunnel(plan) }
    }

    /// Asked for a password again, the script stops ssh, here a shell.
    @Test func aRefusedPasswordIsNotSentAgain() throws {
        let folder = try SSHTunnel.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "".write(toFile: folder + "/secret", atomically: true, encoding: .utf8)
        let process = Process(), said = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "export TTYRANT_SSH_PID=$$ TTYRANT_SSH_AUTH=password; \"$0\" '(me@db) Password: '; sleep 1; echo alive",
            folder + "/answers",
        ]
        process.standardOutput = said
        process.standardError = said
        try process.run()
        let text = String(decoding: said.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(text.contains("Permission denied") && !text.contains("alive"))
    }

    @Test func aPlanSaysWhereToGo() throws {
        #expect(try server.plan(["host": "::1", "port": "5"]).target == "[::1]:5")
        #expect(try server.plan(["host": ""]).target == "localhost:\(server.port)")
        for wrong in [["host": "/tmp"], ["ssh-host": ""], ["port": ""], ["ssh-key": "/nowhere"]] {
            #expect(throws: DatabaseError.self) { try server.plan(wrong) }
        }
        // A host cannot pass for an option.
        #expect(try server.plan(["ssh-host": "-oProxyCommand=x"]).arguments(localPort: 1).suffix(2) == ["--", "-oProxyCommand=x"])
    }
}
