import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost

private final class Here {}

/// The test plugin's methods, as an app feature would list its own.
func method(
    _ name: String, capability: String? = nil, timeLimit: TimeInterval = 20, changes: Bool = false
) -> PluginMethod {
    PluginMethod(role: "test", name: name, capability: capability, timeLimit: timeLimit, changes: changes)
}

/// A plugin in a folder of its own, and a connection to it. Both go away with it.
final class Rig: Sendable {
    let root: URL
    let connection: PluginConnection
    private let log = OSAllocatedUnfairLock(initialState: Data())
    private let endings = OSAllocatedUnfairLock(initialState: [PluginEnding]())
    /// What the plugin asked to have kept, as `field=value`, in the order it was received.
    let keeps = OSAllocatedUnfairLock(initialState: [String]())
    /// What it is answered: nil for kept, or why not.
    let keepProblem = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// While true, saves are not answered: as while the Keychain is being written.
    let holdsAnswers = OSAllocatedUnfairLock(initialState: false)
    /// The pages it had opened.
    let pages = OSAllocatedUnfairLock(initialState: [URL]())

    /// An account with a button, a secret only the plugin writes, and a host it may open pages on.
    static let account: [String: JSON] = [
        "pages": ["example.com"],
        "settings": [
            "account": [
                "name": "Test", "button": ["id": "signIn", "label": "Sign In"],
                "fields": [["id": "session", "type": "kept", "label": "Session"]],
            ]
        ],
    ]

    /// With a `script`, the plugin is that, run by `sh`; otherwise it is the test plugin.
    init(
        script: String? = nil, manifest changes: [String: JSON] = [:],
        settings: PluginSettingValues = .init(),
        limits change: (inout PluginConnection.Limits) -> Void = { _ in }
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-host-\(UUID().uuidString)")
        let plugin = try Self.makePlugin(in: root, script: script, manifest: changes)
        var limits = PluginConnection.Limits()
        // One a test has frozen is not left behind for long when the tests end.
        limits.finish = 1
        change(&limits)
        var events = PluginConnection.Events(
            // Kept to its end only: a flood of errors must not fill the tests' memory either.
            log: { [log] more in log.withLock { $0 = ($0 + more).suffix(1 << 16) } },
            ended: { [endings] ending in endings.withLock { $0.append(ending) } })
        events.keep = { [keeps, keepProblem, holdsAnswers] field, value, done in
            keeps.withLock { $0.append("\(field)=\(value ?? "nil")") }
            Task {
                while holdsAnswers.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
                done(keepProblem.withLock { $0 })
            }
        }
        events.open = { [pages] url in
            pages.withLock { $0.append(url) }
            return true
        }
        connection = PluginConnection(
            plugin, dataFolder: root.appendingPathComponent("data"), appVersion: "0.0.0", limits: limits,
            settings: { settings }, events: events)
    }

    /// Leaves the test plugin a file in its data folder, which tells it how to behave.
    func leave(_ text: String, as name: String) throws {
        let folder = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    /// The test plugin runs from where it was built, unless it `hasOwnProgram`: a copy
    /// in its folder. macOS checks each new file before it first runs, one after another,
    /// so with a copy for every test some would not start in time on a busy machine.
    static func makePlugin(
        in root: URL, script: String? = nil, manifest changes: [String: JSON] = [:], hasOwnProgram: Bool = false
    ) throws -> Plugin {
        let folder = root.appendingPathComponent("plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var manifest: [String: JSON] = [
            "id": "test-plugin", "name": "Test", "version": "1.0.0", "api": 1, "program": "program", "logo": "logo",
            "provides": ["test": ["capabilities": ["extra"]]],
        ]
        let program = folder.appendingPathComponent("program")
        var programFolder: URL?
        if let script {
            manifest["interpreter"] = "sh"
            try Data(script.utf8).write(to: program)
        } else {
            let products = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
            if hasOwnProgram {
                try FileManager.default.copyItem(at: products.appendingPathComponent("test-plugin"), to: program)
            } else {
                manifest["program"] = "test-plugin"
                programFolder = products
            }
        }
        manifest.merge(changes) { $1 }
        try Data("logo".utf8).write(to: folder.appendingPathComponent("logo"))
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(PluginManifest.fileName))
        return try Plugin(folder: folder, programFolder: programFolder)
    }

    deinit {
        connection.stop()
        try? FileManager.default.removeItem(at: root)
    }

    var logged: String { String(decoding: log.withLock { $0 }, as: UTF8.self) }
    var ended: [PluginEnding] { endings.withLock { $0 } }
    var record: [String] {
        let text = try? String(contentsOf: root.appendingPathComponent("data/record"), encoding: .utf8)
        return (text ?? "").split(separator: "\n").map(String.init)
    }

    func pid() async throws -> pid_t { pid_t(try #require(try await connection.call(method("pid")).integer)) }
}

/// Waits until it is so, for 10 seconds at most.
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

/// The error a call fails with; nil when it does not.
func failure(_ work: () async throws -> some Any) async -> PluginError? {
    do {
        _ = try await work()
        return nil
    } catch {
        return error as? PluginError
    }
}

/// Ends the run when a test takes far too long, and says which.
///
/// `.timeLimit` is not enough: it cancels the test, and one that blocks its
/// thread does not notice, so the run would still never end.
struct EndsWhenStuck: SuiteTrait, TestTrait, TestScoping {
    private static let running = OSAllocatedUnfairLock(initialState: [UUID: String]())
    var isRecursive: Bool { true }
    var seconds = 120

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let id = UUID()
        Self.running.withLock { $0[id] = "\(test.name) (\(test.sourceLocation))" }
        // On a queue of its own: a stuck test may hold the threads the others run on.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "plugin-host-tests.stuck"))
        timer.setEventHandler { [seconds] in
            let names = Self.running.withLock { $0.values.sorted() }
            // What was printed before may still be in a buffer.
            fflush(nil)
            let message = "\nStuck: a test did not end within \(seconds) seconds. Not ended:\n"
            FileHandle.standardError.write(Data((message + names.joined(separator: "\n") + "\n").utf8))
            _exit(1)
        }
        timer.schedule(deadline: .now() + .seconds(seconds))
        timer.resume()
        defer {
            timer.cancel()
            Self.running.withLock { $0[id] = nil }
        }
        try await function()
    }
}

extension Trait where Self == EndsWhenStuck {
    static var endsWhenStuck: Self { Self() }
}
