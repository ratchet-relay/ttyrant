import Foundation
import Testing
@testable import TerminalEngine

@Suite struct PTYProcessTests {
    /// Runs a shell command on a pseudo-terminal and returns its output and exit code.
    private func run(_ command: String, columns: Int = 80, rows: Int = 24, directory: String? = nil) async throws -> (String, Int32) {
        let queue = DispatchQueue(label: "pty-test")
        let output = OutputBox()
        let launch = PTYProcess.Launch(
            executable: "/bin/sh", arguments: ["-c", command],
            environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
            directory: directory, columns: columns, rows: rows)
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            do {
                let process = try PTYProcess(
                    launch, callbackQueue: queue,
                    onOutput: { output.append($0) },
                    onExit: { continuation.resume(returning: $0) })
                output.keepAlive = process
            } catch {
                continuation.resume(throwing: error)
            }
        }
        return (output.text, code)
    }

    /// A shell with job control puts what it runs in a group of its own,
    /// in the foreground: that program is named, and the shell alone is not.
    @Test func namesTheProgramInTheForeground() async throws {
        let launch = PTYProcess.Launch(
            executable: "/bin/sh", arguments: ["-c", "set -m; sleep 2"],
            environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
            directory: nil, columns: 80, rows: 24)
        let process = try PTYProcess(launch, callbackQueue: DispatchQueue(label: "pty-test"), onOutput: { _ in }, onExit: { _ in })
        // Until it calls exec, the job is a copy of the shell and has the
        // shell's name: wait for the program itself.
        var name: String?
        for _ in 0..<80 where name != "sleep" {
            try await Task.sleep(for: .milliseconds(25))
            name = process.foregroundJobName
        }
        #expect(name == "sleep")
        #expect(process.hasForegroundJob)
        process.terminate()
    }

    @Test func childGetsAControllingTerminalOfTheRequestedSize() async throws {
        let (text, code) = try await run("tty; stty size", columns: 132, rows: 43)
        #expect(code == 0)
        #expect(text.contains("/dev/ttys"))
        #expect(text.contains("43 132"))
    }

    /// Says something only where the tests begin with less than the app raises it to.
    @Test func childGetsTheLimitOnOpenFilesTheAppBeganWith() async throws {
        OpenFileLimit.raise()
        #expect(OpenFileLimit.current >= min(4096, OpenFileLimit.original))
        let (text, code) = try await run("ulimit -S -n; echo \"$0\"")
        #expect(code == 0)
        #expect(text.hasPrefix("\(OpenFileLimit.originalForShell)\r\n"), "output was: \(text)")
    }

    @Test func childCanOpenItsControllingTerminal() async throws {
        // /dev/tty only opens for a process that has a controlling terminal;
        // job control and Ctrl-C depend on it.
        let (text, _) = try await run("if (: </dev/tty) 2>/dev/null; then echo ctty-yes; else echo ctty-no; fi; ps -o tty= -p $$")
        #expect(text.contains("ctty-yes"), "output was: \(text)")
        // ps shows ?? for a process with no controlling terminal.
        #expect(text.contains("ttys"), "output was: \(text)")
    }

    /// The app parses output off the main queue, and what the output closure
    /// holds is a view, which must not be freed there.
    @Test func outputGetsItsOwnQueueAndIsLetGoOfOnTheCallbackQueue() async throws {
        final class Witness: @unchecked Sendable {
            let freed: @Sendable () -> Void
            init(freed: @escaping @Sendable () -> Void) { self.freed = freed }
            deinit { freed() }
        }
        /// Resumes the continuation the first time only. When the launch
        /// throws, the witness is freed too, and a second resume would crash
        /// the run and hide the error.
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<String, any Error>?
            init(_ continuation: CheckedContinuation<String, any Error>) { self.continuation = continuation }
            func resume(with result: Result<String, any Error>) {
                let continuation = lock.withLock {
                    defer { self.continuation = nil }
                    return self.continuation
                }
                continuation?.resume(with: result)
            }
        }
        let callbacks = DispatchQueue(label: "pty-test.callbacks")
        let outputs = DispatchQueue(label: "pty-test.output")
        let key = DispatchSpecificKey<String>()
        callbacks.setSpecific(key: key, value: "callbacks")
        outputs.setSpecific(key: key, value: "output")
        let seen = OutputBox()
        let launch = PTYProcess.Launch(
            executable: "/bin/sh", arguments: ["-c", "echo hello"],
            environment: ["PATH": "/usr/bin:/bin"])

        let freedOn: String = try await withCheckedThrowingContinuation { continuation in
            let freed = Once(continuation)
            let witness = Witness { freed.resume(with: .success(DispatchQueue.getSpecific(key: key) ?? "elsewhere")) }
            do {
                // Nothing keeps the process but its own reader, so it goes
                // once the program has exited and the terminal is closed.
                _ = try PTYProcess(
                    launch, callbackQueue: callbacks, outputQueue: outputs,
                    onOutput: { bytes in
                        _ = witness
                        seen.append(Array((DispatchQueue.getSpecific(key: key) ?? "elsewhere").utf8)[...])
                        seen.append(bytes)
                    },
                    onExit: { _ in })
            } catch {
                freed.resume(with: .failure(error))
            }
        }
        #expect(freedOn == "callbacks")
        #expect(seen.text.hasPrefix("output"), "output was: \(seen.text)")
        #expect(seen.text.contains("hello"))
    }

    @Test func resizingSignalsTheChild() async throws {
        let queue = DispatchQueue(label: "pty-test")
        let output = OutputBox()
        let launch = PTYProcess.Launch(
            executable: "/bin/sh",
            arguments: ["-c", "trap 'stty size; exit 0' WINCH; echo ready; while :; do sleep 0.05; done"],
            environment: ["PATH": "/usr/bin:/bin"])
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            do {
                let process = try PTYProcess(
                    launch, callbackQueue: queue,
                    onOutput: {
                        output.append($0)
                        if output.text.contains("ready") { output.keepAlive?.resize(columns: 100, rows: 30) }
                    },
                    onExit: { continuation.resume(returning: $0) })
                output.keepAlive = process
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #expect(code == 0)
        #expect(output.text.contains("30 100"), "output was: \(output.text)")
    }

    @Test func childStartsInTheRequestedDirectoryAndReportsItsExitCode() async throws {
        let (text, code) = try await run("pwd; exit 7", directory: "/usr/bin")
        #expect(code == 7)
        #expect(text.contains("/usr/bin"))
    }

    @Test func inputReachesTheChild() async throws {
        let queue = DispatchQueue(label: "pty-test")
        let output = OutputBox()
        let launch = PTYProcess.Launch(
            executable: "/bin/sh", arguments: ["-c", "read line; echo got-$line"],
            environment: ["PATH": "/usr/bin:/bin"])
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            do {
                let process = try PTYProcess(
                    launch, callbackQueue: queue,
                    onOutput: { output.append($0) },
                    onExit: { continuation.resume(returning: $0) })
                output.keepAlive = process
                process.write(Array("hello\n".utf8)[...])
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #expect(code == 0)
        #expect(output.text.contains("got-hello"))
    }

    /// Closing a pane hangs up its shell and lets go of the process in one
    /// step, and the reader ends while the shell is still on its way out. The
    /// shell is waited for all the same, and does not stay behind defunct.
    @Test func aShellHungUpAndLetGoOfAtOnceIsStillWaitedFor() async throws {
        let launch = PTYProcess.Launch(
            executable: "/bin/zsh", arguments: ["-f", "-i"],
            environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"])
        var shells: [pid_t] = []
        for _ in 0..<5 {
            var process: PTYProcess? = try PTYProcess(
                launch, callbackQueue: DispatchQueue(label: "pty-test"), onOutput: { _ in }, onExit: { _ in })
            if let process { shells.append(process.pid) }
            // Time to reach its prompt, where a hangup ends it.
            try await Task.sleep(for: .milliseconds(300))
            process?.terminate()
            process = nil
        }
        // Waited for, a child is no longer ours to ask about.
        func isWaitedFor(_ pid: pid_t) -> Bool {
            var ended = siginfo_t()
            return waitid(P_PID, id_t(pid), &ended, WEXITED | WNOHANG | WNOWAIT) != 0
        }
        for _ in 0..<200 where !shells.allSatisfy(isWaitedFor) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let defunct = shells.filter { !isWaitedFor($0) }
        #expect(defunct.isEmpty, "\(defunct.count) of \(shells.count) shells were never waited for")
        // Not left behind by a run that fails.
        for pid in defunct {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
    }

    @Test func aMissingProgramThrows() {
        let launch = PTYProcess.Launch(executable: "/nonexistent/shell", arguments: ["x"], environment: [:])
        #expect(throws: PTYProcess.LaunchError.self) {
            _ = try PTYProcess(launch, onOutput: { _ in }, onExit: { _ in })
        }
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    var keepAlive: PTYProcess?

    func append(_ slice: ArraySlice<UInt8>) { lock.withLock { bytes.append(contentsOf: slice) } }
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
}
