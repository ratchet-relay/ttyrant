import Darwin
import Foundation
import Synchronization

extension DatabaseDriver {
    /// Connects as the settings say, through an SSH tunnel when they ask for
    /// one. The app connects with this, never with `connect`.
    public func open(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        let settings = try await tunneled(settings)
        guard let tunnel = settings.tunnel else { return try await connect(settings) }
        let before = tunnel.saidSoFar
        do {
            return try await connect(settings)
        } catch let error as DatabaseError where error.kind == .connection {
            // The client library knows only that the line went dead; ssh, a
            // moment later, says why.
            try? await Task.sleep(for: .milliseconds(200))
            throw tunnel.whyUnreachable(since: before) ?? error
        }
    }

    /// The settings with the tunnel they ask for open, or as they are when
    /// they ask for none or have it already. It stays open for as long as
    /// they, or a connection made with them, are around.
    public func tunneled(_ settings: ConnectionSettings) async throws -> ConnectionSettings {
        guard settings.isOn(.ssh), settings.tunnel == nil, connectionFields.contains(where: { $0.section == .ssh })
        else { return settings }
        var settings = settings
        settings.tunnel = try await SSHTunnels.shared.tunnel(SSHTunnelPlan(settings, defaultPort: defaultPort))
        return settings
    }
}

/// One user's hold on a tunnel, which closes some time after the last is gone.
public final class SSHTunnelLease: Sendable, Equatable {
    /// The port on 127.0.0.1 that leads to the database server.
    public let port: UInt16
    private let output: SSHOutput
    private let plan: SSHTunnelPlan
    private let onRelease: @Sendable () -> Void

    init(port: UInt16, output: SSHOutput, plan: SSHTunnelPlan, onRelease: @escaping @Sendable () -> Void) {
        self.port = port
        self.output = output
        self.plan = plan
        self.onRelease = onRelease
    }

    deinit { onRelease() }

    public static func == (one: SSHTunnelLease, other: SSHTunnelLease) -> Bool { one === other }

    /// How many characters ssh has said.
    var saidSoFar: Int { output.text.count }

    /// What ssh said, after its first `count` characters, about not getting
    /// from its server to the database.
    func whyUnreachable(since count: Int) -> DatabaseError? {
        let marker = "open failed: "
        guard let line = output.text.dropFirst(count).split(whereSeparator: \.isNewline).last(where: { $0.contains(marker) }),
            let start = line.range(of: marker)
        else { return nil }
        return DatabaseError(
            kind: .connection,
            message: "The SSH server \(plan.host) could not reach \(plan.target): \(line[start.upperBound...])")
    }
}

/// What a tunnel is made of. Connections whose plans are equal share one.
struct SSHTunnelPlan: Hashable, Sendable {
    enum Authentication: String { case agent, key, password }

    var host: String
    var port: String?
    var user: String?
    var authentication: Authentication
    var identityFile: String?
    /// The password, or the identity file's passphrase.
    var secret: String?
    /// The database server as the SSH server knows it, `host:port`.
    var target: String

    init(_ settings: ConnectionSettings, defaultPort: Int?) throws {
        for field in ConnectionField.sshTunnel {
            if let problem = field.problem(in: settings) {
                throw DatabaseError(kind: .connection, message: "SSH tunnel: \(problem)")
            }
        }
        host = settings["ssh-host"] ?? ""
        port = settings["ssh-port"]
        user = settings["ssh-user"]
        authentication = settings["ssh-auth"].flatMap(Authentication.init) ?? .agent
        switch authentication {
        case .agent: break
        case .key:
            identityFile = settings.path("ssh-key")
            secret = settings["ssh-passphrase"]
        case .password: secret = settings["ssh-password"]
        }
        // No host is the SSH server itself.
        let server = settings["host"] ?? "localhost"
        guard !server.contains("/") else {
            throw DatabaseError(
                kind: .connection, message: "An SSH tunnel needs the database's host name, not the path of a socket.")
        }
        guard let serverPort = settings["port"] ?? defaultPort.map(String.init) else {
            throw DatabaseError(kind: .connection, message: "An SSH tunnel needs the database's port.")
        }
        target = (server.contains(":") && !server.hasPrefix("[") ? "[\(server)]" : server) + ":" + serverPort
    }

    /// What ssh prints once the tunnel is there to use.
    static let ready = "ttyrant-tunnel-is-ready"

    /// The arguments for ssh. Options given here win over `~/.ssh/config`,
    /// which has its say on everything else.
    func arguments(localPort: UInt16) -> [String] {
        var options = [
            // Neither borrowed from a shared connection nor left behind as one.
            "ControlMaster=no", "ControlPath=none", "ControlPersist=no", "ForkAfterAuthentication=no",
            "RemoteCommand=none",
            // A forward of the user's own may be taken by a terminal's ssh:
            // no reason to give up. Whether ours is, `SSHTunnel` looks.
            "ExitOnForwardFailure=no",
            // Runs once the port is listening. Trying the port to find out
            // would reach the database, and MySQL blocks a host for that.
            "PermitLocalCommand=yes", "LocalCommand=echo \(Self.ready)",
            // The level failures to reach the database are told at.
            "LogLevel=INFO",
            "ConnectTimeout=10", "ServerAliveInterval=15", "ServerAliveCountMax=3",
        ]
        switch authentication {
        case .agent: break
        case .key: options.append("IdentitiesOnly=yes")
        case .password:
            options += [
                "PubkeyAuthentication=no", "PreferredAuthentications=password,keyboard-interactive",
                "NumberOfPasswordPrompts=1",
            ]
        }
        var arguments = ["-N", "-T", "-a", "-x", "-L", "127.0.0.1:\(localPort):\(target)"]
        for option in options { arguments += ["-o", option] }
        if let identityFile { arguments += ["-i", identityFile] }
        if let port { arguments += ["-p", port] }
        if let user { arguments += ["-l", user] }
        return arguments + ["--", host]
    }

    /// What ssh's last words mean, for the user.
    func error(_ output: String) -> DatabaseError {
        let command = (["ssh"] + (port.map { ["-p", $0] } ?? []) + [(user.map { $0 + "@" } ?? "") + host])
            .joined(separator: " ")
        if output.contains("HOST IDENTIFICATION HAS CHANGED") {
            return DatabaseError(
                kind: .connection,
                message: "The SSH server \(host) does not have the host key it had before, so the tunnel was not opened.",
                hint: "It may have been set up again, or something may be posing as it. Find out which, then run `\(command)` in a terminal to see what to change.")
        }
        if output.contains("Host key verification failed") {
            return DatabaseError(
                kind: .connection, message: "The SSH server \(host) is not one this Mac knows yet.",
                hint: "Run `\(command)` in a terminal, check the host key it shows and accept it, then try again.")
        }
        // The last lines: a server's banner can come before them.
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("**") && !$0.hasPrefix("Warning: Permanently added") }
        var hint: String?
        if output.contains("Permission denied") {
            hint =
                switch authentication {
                case .agent: "Check the user, and that the SSH agent or ~/.ssh/config has a key the server takes."
                case .key: "Check the user, the identity file and its passphrase."
                case .password: "Check the user and the password."
                }
        }
        let said = lines.isEmpty ? "ssh stopped without saying why." : lines.suffix(3).joined(separator: "\n")
        return DatabaseError(kind: .connection, message: "SSH tunnel: \(said)", hint: hint)
    }
}

/// The open tunnels, each shared by the connections that need the same one.
public final class SSHTunnels: Sendable {
    public static let shared = SSHTunnels()

    /// Asks the user whether to trust a server whose host key is not known,
    /// given what ssh says of it. With nobody to ask, it is not trusted.
    public typealias Trust = @Sendable (_ question: String) async -> Bool
    public func setTrust(_ trust: @escaping Trust) { lock.withLock { self.trust = trust } }
    nonisolated(unsafe) private var trust: Trust?

    /// Guarded by `lock`.
    private final class Entry: @unchecked Sendable {
        let opening: Task<SSHTunnel, any Error>
        var users = 0
        /// Counts the times it was left unused, so an old wait does not
        /// close a tunnel that has been used since.
        var idleSpells = 0

        init(_ opening: Task<SSHTunnel, any Error>) { self.opening = opening }
    }

    private let lock = NSLock()
    nonisolated(unsafe) private var entries: [SSHTunnelPlan: Entry] = [:]
    /// How long an unused tunnel is kept: the Connections panel connects
    /// several times in a row.
    private let linger: TimeInterval
    /// More arguments for ssh, for tests.
    private let extraArguments: [String]

    init(linger: TimeInterval = 10, extraArguments: [String] = []) {
        self.linger = linger
        self.extraArguments = extraArguments
    }

    func tunnel(_ plan: SSHTunnelPlan) async throws -> SSHTunnelLease {
        while true {
            let (entry, isNew) = lock.withLock {
                let known = entries[plan]
                let entry = known ?? Entry(Task { [extraArguments, trust] in
                    try await SSHTunnel.open(plan, trust: trust, extraArguments: extraArguments)
                })
                entries[plan] = entry
                entry.users += 1
                return (entry, known == nil)
            }
            do {
                let tunnel = try await entry.opening.value
                // One that has dropped since makes way for a new one.
                if tunnel.isOpen || isNew {
                    return SSHTunnelLease(port: tunnel.port, output: tunnel.output, plan: plan) { [self] in
                        release(entry, plan)
                    }
                }
                forget(entry, plan)
            } catch {
                forget(entry, plan)
                throw error
            }
        }
    }

    private func forget(_ entry: Entry, _ plan: SSHTunnelPlan) {
        lock.withLock { if entries[plan] === entry { entries[plan] = nil } }
    }

    private func release(_ entry: Entry, _ plan: SSHTunnelPlan) {
        let spell: Int? = lock.withLock {
            entry.users -= 1
            guard entry.users == 0 else { return nil }
            entry.idleSpells += 1
            return entry.idleSpells
        }
        guard let spell else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + linger) { [self] in
            let isUnused = lock.withLock {
                guard entry.users == 0, entry.idleSpells == spell else { return false }
                if entries[plan] === entry { entries[plan] = nil }
                return true
            }
            if isUnused { Task { try? await entry.opening.value.close() } }
        }
    }
}

/// One running `ssh`: the system's, so `~/.ssh/config`, the agent and jump
/// hosts work as they do in a terminal.
final class SSHTunnel: Sendable {
    let port: UInt16
    let output: SSHOutput
    /// The end of a pipe that the script around ssh waits on. It closes when
    /// this process ends, however it ends, and the script then stops ssh.
    private let lifeline: FileHandle

    private init(port: UInt16, output: SSHOutput, lifeline: FileHandle) {
        self.port = port
        self.output = output
        self.lifeline = lifeline
    }

    deinit { close() }

    var isOpen: Bool { !output.hasEnded }

    func close() { try? lifeline.close() }

    /// Runs ssh and stops it when standard input closes. The inner shell
    /// becomes ssh, so it can tell ssh's process id to the script below.
    private static let script = """
        exec 3<&0
        /bin/sh -c 'TTYRANT_SSH_PID=$$ exec /usr/bin/ssh "$@"' sh "$@" </dev/null 3<&- &
        ssh=$!
        { read -r _ <&3; kill $ssh; } >/dev/null 2>&1 &
        watcher=$!
        exec 3<&-
        wait $ssh
        status=$?
        kill $watcher 2>/dev/null
        exit $status
        """

    /// Answers ssh's questions, as there is no terminal to ask in. Whether to
    /// trust a host, a jump host too, is passed on to the app. The secret is
    /// for our own ssh only: one to a jump host must not send it the password.
    ///
    /// A password asked for again was refused. ssh is stopped there: sending
    /// it once more counts as another failed sign-in, and macOS's sshd stops
    /// answering when a second method fails after the first.
    private static let answers = """
        #!/bin/sh
        folder=${0%/*}
        case $1 in
        *"(yes/no"*)
            printf '%s' "$1" >"$folder/question.new" && mv "$folder/question.new" "$folder/question"
            IFS= read -r decision <"$folder/decision" || exit 1
            printf '%s\\n' "$decision"
            exit ;;
        esac
        [ "$PPID" = "$TTYRANT_SSH_PID" ] || exit 1
        case "$TTYRANT_SSH_AUTH:$1" in
        "key:Enter passphrase for key "*) ;;
        password:*[Pp]assword*) ;;
        *) exit 1 ;;
        esac
        IFS= read -r -t 1 secret <"$folder/secret" || {
            [ "$TTYRANT_SSH_AUTH" = password ] || exit 1
            echo "Permission denied: the server did not accept the password." >&2
            kill "$PPID"
            exit 1
        }
        printf '%s\\n' "$secret"
        """

    /// Time for the user to approve the use of a key, which some agents ask.
    private static let patience: TimeInterval = 60

    static func open(
        _ plan: SSHTunnelPlan, trust: SSHTunnels.Trust? = nil, extraArguments: [String] = []
    ) async throws -> SSHTunnel {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try openBlocking(plan, trust, extraArguments) })
            }
        }
    }

    private static func openBlocking(
        _ plan: SSHTunnelPlan, _ trust: SSHTunnels.Trust?, _ extraArguments: [String]
    ) throws -> SSHTunnel {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // The secret goes through a pipe: a file would put it on the disk, and
        // the environment would show it to whatever ssh runs.
        let secretEnd = try makePipe(folder + "/secret")
        defer { Darwin.close(secretEnd) }
        let decisionEnd = try makePipe(folder + "/decision")
        defer { Darwin.close(decisionEnd) }

        // Another process can take the port before ssh does.
        for _ in 0..<3 {
            if let secret = plan.secret {
                var leftOver = [UInt8](repeating: 0, count: 1024)
                while read(secretEnd, &leftOver, leftOver.count) > 0 {}
                // A passphrase can be asked for several times, a password once.
                for _ in 0..<(plan.authentication == .password ? 1 : 3) { put(secret, in: secretEnd) }
            }
            let tunnel = try start(plan, port: freePort(), folder: folder, extraArguments)
            var deadline = Date(timeIntervalSinceNow: patience)
            var isRefused = false
            var isReady = false
            while !isReady, !tunnel.output.hasEnded, Date() < deadline {
                isReady = tunnel.output.wait(for: SSHTunnelPlan.ready, until: Date(timeIntervalSinceNow: 0.1))
                let asked = folder + "/question"
                guard !isReady, let question = try? String(contentsOfFile: asked, encoding: .utf8) else { continue }
                try? FileManager.default.removeItem(atPath: asked)
                let isTrusted = ask(trust, question)
                isRefused = isRefused || (trust != nil && !isTrusted)
                put(isTrusted ? "yes" : "no", in: decisionEnd)
                // The user's time to think is not ssh's to answer.
                deadline = Date(timeIntervalSinceNow: patience)
            }
            // What came with its last words.
            isReady = isReady || tunnel.output.text.contains(SSHTunnelPlan.ready)
            if tunnel.output.text.contains("cannot listen to port: \(tunnel.port)") {
                tunnel.close()
                continue
            }
            if isReady { return tunnel }
            let hasEnded = tunnel.output.hasEnded
            tunnel.close()
            if isRefused {
                throw DatabaseError(
                    kind: .connection, message: "The SSH server was not trusted, so the tunnel was not opened.")
            }
            throw hasEnded
                ? plan.error(tunnel.output.text)
                : DatabaseError(kind: .connection, message: "The SSH server \(plan.host) took too long to let us in.")
        }
        throw DatabaseError(kind: .connection, message: "SSH tunnel: no free port was found on this Mac.")
    }

    private static func ask(_ trust: SSHTunnels.Trust?, _ question: String) -> Bool {
        guard let trust else { return false }
        final class Answer: Sendable {
            let isTrusted = Mutex(false)
        }
        let answer = Answer()
        let isAnswered = DispatchSemaphore(value: 0)
        Task {
            let isTrusted = await trust(question)
            answer.isTrusted.withLock { $0 = isTrusted }
            isAnswered.signal()
        }
        isAnswered.wait()
        return answer.isTrusted.withLock { $0 }
    }

    /// A pipe with a name, open at both ends so neither waits for the other.
    private static func makePipe(_ path: String) throws -> Int32 {
        guard mkfifo(path, 0o600) == 0 else { throw failure("make a pipe") }
        let end = Darwin.open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard end >= 0 else { throw failure("open a pipe") }
        return end
    }

    private static func put(_ line: String, in pipe: Int32) {
        let bytes = Array((line + "\n").utf8)
        _ = write(pipe, bytes, bytes.count)
    }

    private static func start(
        _ plan: SSHTunnelPlan, port: UInt16, folder: String, _ extraArguments: [String]
    ) throws -> SSHTunnel {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh"] + extraArguments + plan.arguments(localPort: port)
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS"] = folder + "/answers"
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["TTYRANT_SSH_AUTH"] = plan.authentication.rawValue
        // A ProxyCommand may be Homebrew's, which an app from the Dock does not find.
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = environment

        let input = Pipe()
        // A shell in a terminal tab must not hold the pipe open after us.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardInput = input
        // Both into one, so what ssh says stays in order.
        let said = Pipe()
        process.standardOutput = said
        process.standardError = said
        let output = SSHOutput()
        said.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                output.end()
            } else {
                output.append(data)
            }
        }
        // Something ssh ran may still hold the pipe: it has ended all the same.
        process.terminationHandler = { _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { output.end() }
        }
        do {
            try process.run()
        } catch {
            said.fileHandleForReading.readabilityHandler = nil
            throw DatabaseError(kind: .connection, message: "ssh could not be started: \(error.localizedDescription)")
        }
        return SSHTunnel(port: port, output: output, lifeline: input.fileHandleForWriting)
    }

    /// A folder only this user can look into, with the script that answers.
    static func makeFolder() throws -> String {
        var template = Array((NSTemporaryDirectory() + "ttyrant-ssh.XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { throw failure("make a folder") }
        let folder = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard FileManager.default.createFile(
            atPath: folder + "/answers", contents: Data(answers.utf8), attributes: [.posixPermissions: 0o700])
        else {
            try? FileManager.default.removeItem(atPath: folder)
            throw failure("write a file")
        }
        return folder
    }

    /// A port nothing on 127.0.0.1 listens on now.
    static func freePort() throws -> UInt16 {
        let probe = socket(AF_INET, SOCK_STREAM, 0)
        guard probe >= 0 else { throw failure("open a socket") }
        defer { Darwin.close(probe) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isBound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(probe, $0, length) == 0 && getsockname(probe, $0, &length) == 0
            }
        }
        guard isBound else { throw failure("find a free port") }
        return UInt16(bigEndian: address.sin_port)
    }

    private static func failure(_ what: String) -> DatabaseError {
        DatabaseError(
            kind: .connection, message: "SSH tunnel: could not \(what): \(String(cString: strerror(errno)))")
    }
}

/// What an ssh has said so far, and whether it is over.
final class SSHOutput: @unchecked Sendable {
    private let condition = NSCondition()
    private var data = Data()
    private var isOver = false

    var text: String { condition.withLock { String(decoding: data, as: UTF8.self) } }
    var hasEnded: Bool { condition.withLock { isOver } }

    func append(_ more: Data) {
        condition.withLock {
            data.append(more)
            condition.broadcast()
        }
    }

    func end() {
        condition.withLock {
            isOver = true
            condition.broadcast()
        }
    }

    /// Whether it said the word before it ended and before the deadline.
    func wait(for word: String, until deadline: Date) -> Bool {
        condition.withLock {
            while data.range(of: Data(word.utf8)) == nil {
                guard !isOver, condition.wait(until: deadline) else { return false }
            }
            return true
        }
    }
}
