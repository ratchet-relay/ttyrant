import Darwin
import Foundation

/// What a script started from the user's shell finds: programs, and variables by name.
public struct UserShell: Equatable, Sendable {
    /// The folders of its `PATH`, in order.
    public var path: [String]
    /// The names of the variables it exports. Their values are not kept.
    public var exported: [String]

    init(environment: [String: String], morePlaces: [String] = []) {
        var seen: Set<String> = []
        path = ((environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init) + morePlaces)
            .filter { $0.hasPrefix("/") && seen.insert($0).inserted }
        exported = environment.keys.filter {
            $0.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil && $0 != "_" && !$0.hasPrefix("__CF") && !$0.hasPrefix("TTYRANT_")
        }
        exported = BashName.inOrder(exported)
    }

    /// What the app knows without asking a shell: its own environment, and
    /// where Homebrew puts programs.
    public static func fallback(environment: [String: String] = ProcessInfo.processInfo.environment) -> UserShell {
        UserShell(environment: inPane(environment), morePlaces: ["/opt/homebrew/bin", "/usr/local/bin"])
    }

    /// Asks `shell`, started as a terminal starts it: a login shell, and an
    /// interactive one, as many set their `PATH` in `.zshrc`. That runs
    /// whatever is in those files, so it is ended after `limit` seconds. Nil
    /// when it did not answer. Blocks: call it off the main thread.
    public static func ask(
        _ shell: String, environment: [String: String] = ProcessInfo.processInfo.environment, limit: TimeInterval = 10
    ) -> UserShell? {
        // Those files may print something too.
        let mark = "ttyrant-\(UUID().uuidString)"
        let ends = Data(mark.utf8)
        func answer(in output: Data) -> Data? {
            guard let start = output.range(of: ends), let end = output.range(of: ends, in: start.upperBound..<output.endIndex)
            else { return nil }
            return output[start.upperBound..<end.lowerBound]
        }
        let command = "/bin/echo \(mark); /usr/bin/env -0; /bin/echo \(mark)"
        let output = run([shell, "-l", "-i", "-c", command], environment: inPane(environment), limit: limit) { answer(in: $0) != nil }
        guard let output, let answer = answer(in: output) else { return nil }
        var found: [String: String] = [:]
        for entry in answer.drop(while: { $0 == 10 }).split(separator: 0) {
            let parts = String(decoding: entry, as: UTF8.self).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { found[String(parts[0])] = String(parts[1]) }
        }
        return found["PATH"] == nil ? nil : UserShell(environment: found)
    }

    /// The names of the programs in its `PATH`, in order, without those that
    /// a script would have to quote. Reads all of its folders: call it off the main thread.
    public func programs() -> [String] {
        var found: Set<String> = []
        let files = FileManager.default
        for folder in path {
            for name in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where !found.contains(name) && BashName.isPlain(name) {
                var isFolder: ObjCBool = false
                let file = folder + "/" + name
                if files.isExecutableFile(atPath: file), files.fileExists(atPath: file, isDirectory: &isFolder), !isFolder.boolValue {
                    found.insert(name)
                }
            }
        }
        return BashName.inOrder(Array(found))
    }

    /// The environment a shell in a pane starts with, without what is left
    /// over when the app was itself started from a pane or a Claude session.
    private static func inPane(_ environment: [String: String]) -> [String: String] {
        var environment = environment.filter { !$0.key.hasPrefix("TTYRANT_") && $0.key != "CLAUDECODE" }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "ttyrant"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        return environment
    }

    /// Runs a command until its output is whole, and returns that. Nil when it
    /// ended or the time was up before.
    ///
    /// It has a session of its own. An interactive shell would otherwise take
    /// the terminal the app was started from, or stop to wait for it, and what
    /// it leaves running ends with it. It ignores being asked to end, so it is
    /// killed, and `Process` can do neither.
    private static func run(
        _ command: [String], environment: [String: String], limit: TimeInterval, isWhole: (Data) -> Bool
    ) -> Data? {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        let (reading, writing) = (ends[0], ends[1])
        defer { close(reading) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writing, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, NSHomeDirectory())
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var arguments: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        var variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        var pid: pid_t = 0
        let started = posix_spawn(&pid, command[0], &actions, &attributes, &arguments, &variables)
        close(writing)
        guard started == 0 else { return nil }

        let deadline = ContinuousClock.now + .seconds(limit)
        func left() -> Int32 { Int32(clamping: Int((ContinuousClock.now.duration(to: deadline) / .milliseconds(1)).rounded(.up))) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while left() > 0, !isWhole(output) {
            var waiting = pollfd(fd: reading, events: Int16(POLLIN), revents: 0)
            let ready = poll(&waiting, 1, left())
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(reading, &buffer, buffer.count)
            // More than any environment is something that goes on printing.
            guard count > 0, output.count < 8 << 20 else { break }
            output.append(contentsOf: buffer[..<count])
        }
        let isDone = isWhole(output)
        // It has the rest of the time to end by itself, as it may be writing its history.
        while isDone, left() > 0 {
            var ended = siginfo_t()
            // Not reaped yet: until then its number, and so its group's, is not given out again.
            guard waitid(P_PID, id_t(pid), &ended, WEXITED | WNOHANG | WNOWAIT) == 0, ended.si_pid == 0 else { break }
            usleep(10_000)
        }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return isDone ? output : nil
    }
}
