import Foundation
import os
import PluginKit
import TerminalEngine
import Testing
@testable import PluginHost

/// However a plugin misbehaves, the main thread and the terminals carry on.
@Suite(.serialized, .endsWhenStuck) struct ResponsivenessTests {
    @Test(arguments: ["freeze", "crash", "floodLines", "floodEmptyLines", "floodOneLine", "floodErrors", "bigStream"])
    func theMainThreadAndATerminalCarryOn(_ name: String) async throws {
        let rig = try Rig()
        _ = try await rig.pid()

        let heard = OSAllocatedUnfairLock(initialState: "")
        let terminal = try PTYProcess(
            .init(executable: "/bin/cat", arguments: [], environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"]),
            callbackQueue: DispatchQueue(label: "plugin-host-tests.pty"),
            onOutput: { bytes in heard.withLock { $0 += String(decoding: bytes, as: UTF8.self) } }, onExit: { _ in })
        defer { terminal.terminate() }

        let misbehaving = Task {
            if name == "bigStream" {
                // Taken as fast as it comes, so that it goes on.
                for try await _ in try rig.connection.stream(method(name)) {}
            } else {
                _ = try await rig.connection.call(method(name))
            }
        }
        defer { misbehaving.cancel() }

        // A hang would last for good; a second leaves room for a busy machine.
        let limit = Duration.seconds(1)
        let start = ContinuousClock.now
        var round = 0
        var slowestMain = Duration.zero
        var slowestEcho = Duration.zero
        while ContinuousClock.now - start < .milliseconds(1500) {
            round += 1
            let asked = ContinuousClock.now
            await MainActor.run {}
            slowestMain = max(slowestMain, ContinuousClock.now - asked)

            let mark = "round-\(round)-"
            let typed = ContinuousClock.now
            terminal.write(ArraySlice(Array((mark + "\n").utf8)))
            #expect(await eventually { heard.withLock { $0.contains(mark) } })
            slowestEcho = max(slowestEcho, ContinuousClock.now - typed)
        }
        #expect(slowestMain < limit)
        #expect(slowestEcho < limit)
    }

    /// Asking has to return at once, also when the plugin is far behind.
    @MainActor @Test func askingFromTheMainThreadDoesNotWait() async throws {
        let rig = try Rig()
        _ = try await rig.pid()
        let frozen = Task { try await rig.connection.call(method("freeze")) }
        try await Task.sleep(for: .milliseconds(200))
        let big = JSON.string(String(repeating: "x", count: 200_000))
        let started = ContinuousClock.now
        let streams = try (0..<20).map { _ in try rig.connection.stream(method("echo"), big) }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(streams.count == 20)
        frozen.cancel()
    }
}
