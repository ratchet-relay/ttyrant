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

    @Test func childGetsAControllingTerminalOfTheRequestedSize() async throws {
        let (text, code) = try await run("tty; stty size", columns: 132, rows: 43)
        #expect(code == 0)
        #expect(text.contains("/dev/ttys"))
        #expect(text.contains("43 132"))
    }

    @Test func childCanOpenItsControllingTerminal() async throws {
        // /dev/tty only opens for a process that has a controlling terminal;
        // job control and Ctrl-C depend on it.
        let (text, _) = try await run("if (: </dev/tty) 2>/dev/null; then echo ctty-yes; else echo ctty-no; fi; ps -o tty= -p $$")
        #expect(text.contains("ctty-yes"), "output was: \(text)")
        // ps shows ?? for a process with no controlling terminal.
        #expect(text.contains("ttys"), "output was: \(text)")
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
