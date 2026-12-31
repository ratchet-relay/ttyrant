import Darwin
import DatabaseDriver
import Foundation

/// Asks Azure's command-line tool, `az`, for what signs in to a server as the user
/// `az` is signed in as. It is asked at each connect, as it keeps and renews its own, and
/// what it answers is never written anywhere or put in an error.
struct EntraToken: Sendable {
    /// An app started from the Dock has only the system's folders in its `PATH`.
    static let places = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        + ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]

    /// Where to look for `az`, in order.
    var places = Self.places
    /// It answers in under a second, or a few when it has to renew what it has.
    var patience: TimeInterval = 30

    /// Azure SQL's name for itself, in every region of the public cloud.
    private static let resource = "https://database.windows.net/"

    private static let installPage = "https://learn.microsoft.com/cli/azure/install-azure-cli-macos"

    private var az: String? { places.map { $0 + "/az" }.first(where: FileManager.default.isExecutableFile) }

    /// What the connection form says of it, so that who has no `az` finds out before connecting.
    var note: String {
        az == nil
            ? "Needs Azure's az command, which was not found. [How to install it](\(Self.installPage))"
            : "With Azure's az command, as the user it is signed in as. No user or password is needed."
    }

    /// `tenant` is an ID or a domain; the one `az` is set to when nil.
    func ask(tenant: String?) async throws -> String {
        guard let az else {
            throw Self.problem(
                "Signing in with Entra ID needs Azure's command-line tool, az, which was not found.",
                hint: "Install it with “brew install azure-cli”, or as \(Self.installPage) says. Then run “\(Self.login(tenant))”.")
        }
        var arguments = ["account", "get-access-token", "--resource", Self.resource, "--output", "json", "--only-show-errors"]
        // In one piece, so that one that starts with a dash is no option.
        if let tenant { arguments.append("--tenant=\(tenant)") }
        let said = try await run(az, arguments)
        if said.status == 0, let token = Self.token(in: said.output) { return token }
        throw Self.failure(said.errors, tenant: tenant)
    }

    /// Without the option, `az` keeps no sign-in of someone who may use a database but has no subscription.
    private static func login(_ tenant: String?) -> String {
        (["az login"] + (tenant.map { ["--tenant \($0)"] } ?? []) + [noSubscription]).joined(separator: " ")
    }
    private static let noSubscription = "--allow-no-subscriptions"

    static func token(in output: Data) -> String? {
        struct Answer: Decodable { var accessToken: String }
        guard let token = (try? JSONDecoder().decode(Answer.self, from: output))?.accessToken, !token.isEmpty,
            // The library sends it byte by byte.
            token.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else { return nil }
        return token
    }

    static func failure(_ errors: String, tenant: String?) -> DatabaseError {
        let lines = errors.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            // What went wrong is above it.
            .filter { !$0.isEmpty }.prefix { !$0.hasPrefix("Traceback ") }
        let words = lines.joined(separator: "\n")
        let detail = words.isEmpty ? nil : String(words.prefix(1000))
        // When Entra refuses, az gives the command with the tenant and the scope, and without those a tenant that wants
        // another proof goes on refusing. It gives the same for what no sign-in mends, such as a tenant that is not there.
        if let command = lines.first(where: { $0.hasPrefix("az login") }) {
            return problem("Entra ID gave no sign-in for Azure SQL.", detail: detail, hint: "Run “\(command) \(noSubscription)” in a terminal, then connect again.")
        }
        // For no account.
        if words.contains("az login") {
            return problem("The az command is not signed in to Azure, or has to sign in again.", detail: detail, hint: "Run “\(login(tenant))” in a terminal, then connect again.")
        }
        return problem("The az command gave no sign-in for Azure SQL.", detail: detail)
    }

    private static func problem(_ message: String, detail: String? = nil, hint: String? = nil) -> DatabaseError {
        var error = DatabaseError(kind: .connection, message: message)
        error.detail = detail
        error.hint = hint
        return error
    }

    // MARK: Running it

    private struct Said: Sendable {
        var status: Int32
        var output: Data
        var errors: String
    }

    /// The program that runs, which may be canceled from another thread, even before it has started.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var wasCanceled = false

        var isCanceled: Bool { lock.withLock { wasCanceled } }

        func start(_ process: Process) throws {
            try lock.withLock {
                guard !wasCanceled else { throw CancellationError() }
                try process.run()
                self.process = process
            }
        }

        func cancel() {
            lock.withLock {
                wasCanceled = true
                if let process, process.isRunning { process.terminate() }
            }
        }
    }

    /// Canceling the task ends it.
    private func run(_ program: String, _ arguments: [String]) async throws -> Said {
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try runBlocking(program, arguments, running) })
                }
            }
        } onCancel: {
            running.cancel()
        }
    }

    private func runBlocking(_ program: String, _ arguments: [String], _ running: Running) throws -> Said {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TTYRANT_") }
        // It starts with `env bash`, and may look for its Python.
        environment["PATH"] = places.joined(separator: ":")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let hasEnded = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in hasEnded.signal() }

        do {
            try running.start(process)
        } catch let error where !(error is CancellationError) {
            throw Self.problem("The az command could not be started: \(error.localizedDescription)")
        }
        // Read while it runs, or a full pipe would stop it. On this thread: with many busy, another may come too late.
        var said = [Data(), Data()]
        var open = [output, errors].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        for end in open { _ = fcntl(end.fd, F_SETFL, fcntl(end.fd, F_GETFL) | O_NONBLOCK) }
        /// Takes what is there now. A closed end is left out from then on.
        func read() {
            var buffer = [UInt8](repeating: 0, count: 65536)
            for index in open.indices where open[index].fd >= 0 {
                var count = Darwin.read(open[index].fd, &buffer, buffer.count)
                while count > 0 {
                    said[index].append(contentsOf: buffer[..<count])
                    count = Darwin.read(open[index].fd, &buffer, buffer.count)
                }
                if count == 0 || (errno != EAGAIN && errno != EINTR) { open[index].fd = -1 }
            }
        }
        let deadline = DispatchTime.now() + patience
        var isOver = false
        while !isOver, !running.isCanceled, DispatchTime.now() < deadline {
            if open.contains(where: { $0.fd >= 0 }) {
                poll(&open, nfds_t(open.count), 50)
                // Asked before the reading, so that all it wrote is read. What it
                // started, and left running, can hold the pipes open.
                isOver = hasEnded.wait(timeout: .now()) == .success
                read()
            } else {
                isOver = hasEnded.wait(timeout: .now() + .milliseconds(50)) == .success
            }
        }
        // Without waiting for it to end.
        if running.isCanceled { throw CancellationError() }
        guard isOver else {
            kill(process.processIdentifier, SIGKILL)
            throw Self.problem("The az command did not answer within \(Int(patience)) seconds.", hint: "Try “az account get-access-token --resource \(Self.resource) --query expiresOn” in a terminal.")
        }
        return Said(status: process.terminationStatus, output: said[0], errors: String(decoding: said[1], as: UTF8.self))
    }
}
