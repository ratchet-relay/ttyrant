import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost
import TTYrantKit

/// The test plugin under a supervisor, with folders of its own.
private final class Watched: Sendable {
    let root: URL
    let supervisor: PluginSupervisor

    init(isOn: Bool = true, manifest: [String: JSON] = [:], patience: PluginSupervisor.Patience = .init(),
        objection: @escaping @Sendable () -> PluginObjection? = { nil }
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-host-\(UUID().uuidString)")
        supervisor = PluginSupervisor(
            try Rig.makePlugin(in: root, manifest: manifest), isOn: isOn, folders: PluginFolders(root: root),
            appVersion: "0.0.0", patience: patience, objection: objection)
    }

    deinit {
        supervisor.turn(on: false)
        try? FileManager.default.removeItem(at: root)
    }

    func pid() async throws -> pid_t { pid_t(try #require(try await supervisor.call(method("pid")).integer)) }

    func crash() async { _ = await failure { try await supervisor.call(method("crash")) } }

    var log: String { (try? String(contentsOf: supervisor.log.url, encoding: .utf8)) ?? "" }
    var runs: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("running").path)) ?? []
    }
}

@Suite(.endsWhenStuck) struct PluginSupervisorTests {
    @Test func startsOnlyWhenItIsNeeded() async throws {
        let watched = try Watched()
        #expect(watched.supervisor.status == .idle)
        let pid = try await watched.pid()
        #expect(watched.supervisor.status == .running)
        #expect(watched.runs == ["\(pid).json"])
    }

    @Test func startsAgainAfterACrashAndStaysOffAfterTheThird() async throws {
        let watched = try Watched()
        var pids: Set<pid_t> = []
        for _ in 0..<2 {
            pids.insert(try await watched.pid())
            await watched.crash()
            // By itself, without a call to need it.
            #expect(await eventually { watched.supervisor.status == .running })
        }
        pids.insert(try await watched.pid())
        #expect(pids.count == 3)
        await watched.crash()
        let crashed = PluginEnding.killed(signal: SIGKILL)
        #expect(watched.supervisor.status == .stopped(crashed))
        #expect(await failure { try await watched.supervisor.call(method("echo")) } == .ended(crashed, .notSent))
        #expect(await eventually { watched.runs.isEmpty })
        #expect(await eventually { watched.log.contains("stays off until it is restarted") })

        watched.supervisor.restart()
        #expect(!pids.contains(try await watched.pid()))
        // The count starts over.
        await watched.crash()
        #expect(await eventually { watched.supervisor.status == .running })
    }

    @Test func crashesLongAgoDoNotCount() async throws {
        var patience = PluginSupervisor.Patience()
        patience.window = 0.2
        let watched = try Watched(patience: patience)
        for _ in 0..<4 {
            _ = try await watched.pid()
            await watched.crash()
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(await eventually { watched.supervisor.status == .running })
    }

    @Test func aChangeIsNotSentAgainAfterTheRestart() async throws {
        let watched = try Watched()
        #expect(
            await failure { try await watched.supervisor.call(method("change", changes: true)) }
                == .ended(.killed(signal: SIGKILL), .unknown))
        _ = try await watched.pid()
        let record = try String(contentsOf: watched.root.appendingPathComponent("data/test-plugin/record"), encoding: .utf8)
        #expect(record == "changed\n")
    }

    @Test func oneThatCannotBeUsedIsNotTriedAgain() async throws {
        let watched = try Watched(manifest: ["interpreter": "no-such-program"])
        _ = await failure { try await watched.supervisor.call(method("echo")) }
        #expect(watched.supervisor.status == .stopped(.unfit("It needs no-such-program, which was not found on this Mac.")))
    }

    @Test func oneThatCouldNotBeCheckedStartsByItselfOnceItCan() async throws {
        let answer = OSAllocatedUnfairLock<PluginObjection?>(initialState: .unknown("Not now."))
        let asked = OSAllocatedUnfairLock(initialState: 0)
        var patience = PluginSupervisor.Patience()
        patience.retry = 0.05
        patience.longestRetry = 0.1
        let watched = try Watched(patience: patience) {
            asked.withLock { $0 += 1 }
            return answer.withLock { $0 }
        }
        #expect(await failure { try await watched.pid() } == .ended(.unchecked("Not now."), .notSent))
        #expect(watched.supervisor.status == .waiting(.unchecked("Not now.")))
        // More often than crashes are allowed, and never started.
        #expect(await eventually { asked.withLock { $0 } > 4 })
        #expect(!watched.log.contains("Started"))
        answer.withLock { $0 = nil }
        #expect(await eventually { watched.supervisor.status == .running })
    }

    @Test func aCallTriesOneThatCouldNotBeCheckedAtOnce() async throws {
        let answer = OSAllocatedUnfairLock<PluginObjection?>(initialState: .unknown("Not now."))
        var patience = PluginSupervisor.Patience()
        patience.retry = 600
        let watched = try Watched(patience: patience) { answer.withLock { $0 } }
        _ = await failure { try await watched.pid() }
        answer.withLock { $0 = nil }
        _ = try await watched.pid()
        #expect(watched.supervisor.status == .running)
    }

    @Test func oneTurnedOffWhileItWaitsIsNotTriedAgain() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        var patience = PluginSupervisor.Patience()
        patience.retry = 0.2
        let watched = try Watched(patience: patience) {
            asked.withLock { $0 += 1 }
            return .unknown("Not now.")
        }
        _ = await failure { try await watched.pid() }
        watched.supervisor.turn(on: false)
        try await Task.sleep(for: .milliseconds(500))
        #expect(asked.withLock { $0 } == 1 && watched.supervisor.status == .off)
    }

    @Test func turningItOffStopsItAndOnLetsItStartAgain() async throws {
        let watched = try Watched()
        let pid = try await watched.pid()
        watched.supervisor.turn(on: false)
        #expect(watched.supervisor.status == .off)
        #expect(await failure { try await watched.supervisor.call(method("echo")) } == .off)
        #expect(await eventually { !isRunning(pid) })
        watched.supervisor.restart()
        #expect(watched.supervisor.status == .off)
        watched.supervisor.turn(on: true)
        #expect(watched.supervisor.status == .idle)
        #expect(try await watched.pid() != pid)
    }

    @Test func quittingWaitsForPluginsButNotForLong() async throws {
        let good = try Watched()
        let goodPID = try await good.pid()
        let clock = ContinuousClock()
        let quick = clock.measure { PluginSupervisor.stopForQuit([good.supervisor], within: 5) }
        // Its input closed and it went, long before anyone made it.
        #expect(quick < .milliseconds(1500))
        #expect(!isRunning(goodPID))

        let frozen = try Watched()
        let frozenPID = try await frozen.pid()
        let call = Task { try await frozen.supervisor.call(method("freeze")) }
        try await Task.sleep(for: .milliseconds(200))
        let slow = clock.measure { PluginSupervisor.stopForQuit([frozen.supervisor], within: 0.5) }
        #expect(slow < .seconds(1))
        #expect(await eventually { !isRunning(frozenPID) })
        #expect(await failure { try await call.value } == .ended(.stopped, .nothingChanged))
    }
}

@Suite(.endsWhenStuck) struct PluginRunsTests {
    private let runs = PluginRuns(
        folder: FileManager.default.temporaryDirectory.appendingPathComponent("plugin-runs-\(UUID().uuidString)"))

    /// A program that goes on until it is ended.
    private func start(_ command: String = "sleep 600 & wait") throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        // One left behind must not hold the output of the run open.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: runs.folder.path)) ?? []).sorted() }

    @Test func endsWhatACrashedAppLeftAndNothingElse() async throws {
        defer { try? FileManager.default.removeItem(at: runs.folder) }
        let app = try start()
        let (left, ours, reused) = (try start(), try start(), try start())
        defer { for process in [app, left, ours, reused] where process.isRunning { process.terminate() } }
        // Its shell has started the program it waits for.
        #expect(await eventually { !ProcessIdentity.descendants(of: left.processIdentifier).isEmpty })
        let child = try #require(ProcessIdentity.descendants(of: left.processIdentifier).first)

        runs.add(left.processIdentifier, app: app.processIdentifier)
        runs.add(ours.processIdentifier)
        runs.add(reused.processIdentifier, app: app.processIdentifier)
        // As if the number had been given to another program since.
        let file = runs.folder.appendingPathComponent("\(reused.processIdentifier).json")
        var run = try JSONDecoder().decode([String: JSON].self, from: Data(contentsOf: file))
        guard case .object(var plugin) = run["plugin"] else { throw CocoaError(.coderReadCorrupt) }
        plugin["seconds"] = 1
        run["plugin"] = .object(plugin)
        try JSONEncoder().encode(run).write(to: file)

        kill(-app.processIdentifier, SIGKILL)
        // Not `waitUntilExit()`: it may never return on another thread than the one that
        // started the process, and this test may be on another one after each `await`.
        try #require(await eventually { !app.isRunning })
        runs.endLeftovers()

        #expect(await eventually { !left.isRunning && !isRunning(child.pid) })
        #expect(ours.isRunning)
        #expect(reused.isRunning)
        #expect(files == ["\(ours.processIdentifier).json"])
        for process in [ours, reused] { kill(-process.processIdentifier, SIGKILL) }
    }

    @Test func leavesANewerBuildsFileAlone() throws {
        defer { try? FileManager.default.removeItem(at: runs.folder) }
        try FileManager.default.createDirectory(at: runs.folder, withIntermediateDirectories: true)
        try Data(#"{"version": 99}"#.utf8).write(to: runs.folder.appendingPathComponent("1.json"))
        try Data("not JSON".utf8).write(to: runs.folder.appendingPathComponent("2.json"))
        runs.endLeftovers()
        #expect(files == ["1.json"])
    }
}

@Suite(.endsWhenStuck) struct PluginLogTests {
    private func size(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    private func makeLog(perSecond: Int, size: Int) -> PluginLog {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-log-\(UUID().uuidString)")
        return PluginLog(url: folder.appendingPathComponent("test.log"), perSecond: perSecond, size: size)
    }

    @Test func leavesOutWhatIsTooMuchAndSaysSo() async throws {
        let log = makeLog(perSecond: 1000, size: 1 << 20)
        defer { try? FileManager.default.removeItem(at: log.url.deletingLastPathComponent()) }
        log.add(Data(repeating: UInt8(ascii: "a"), count: 900))
        log.add(Data(repeating: UInt8(ascii: "b"), count: 900))
        log.add(Data(repeating: UInt8(ascii: "c"), count: 900))
        log.note("still heard")
        await log.prepareToShow()
        #expect(await eventually { size(log.url) > 1100 && text(log.url).contains("1700 bytes left out") })
        let text = text(log.url)
        #expect(text.filter { $0 == "a" }.count >= 900)
        #expect(!text.contains("ccc"))
        #expect(text.contains("still heard"))
    }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    @Test func startsOverWhenItIsFullAndKeepsTheOneBefore() async throws {
        let log = makeLog(perSecond: 1 << 20, size: 1000)
        defer { try? FileManager.default.removeItem(at: log.url.deletingLastPathComponent()) }
        for letter in "abcde" { log.add(Data(repeating: letter.asciiValue!, count: 400)) }
        await log.prepareToShow()
        #expect(text(log.url) == String(repeating: "e", count: 400))
        #expect(text(log.previousURL) == String(repeating: "c", count: 400) + String(repeating: "d", count: 400))
        let permissions = try FileManager.default.attributesOfItem(atPath: log.url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    /// A plugin printing without end fills neither the disk nor the memory.
    @Test func aFloodOfErrorsStaysWithinTheLimits() async throws {
        let watched = try Watched()
        _ = try await watched.supervisor.call(method("floodErrors"))
        try await Task.sleep(for: .milliseconds(1200))
        #expect(try await watched.supervisor.call(method("echo"), 1) == 1)
        #expect(await eventually { watched.log.contains("bytes left out") })
        #expect(size(watched.supervisor.log.url) <= 1 << 20)
    }
}
