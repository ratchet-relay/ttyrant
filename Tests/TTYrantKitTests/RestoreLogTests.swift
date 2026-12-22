import Foundation
import Testing
@testable import TTYrantKit

@Suite struct RestoreLogTests {
    /// A scratch directory with the scripts installed and `log` as the restore log.
    private func integration(log: String) throws -> ShellIntegration {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        let integration = ShellIntegration(root: root)
        try integration.install()
        try Data(log.utf8).write(to: integration.restoreLog)
        return integration
    }

    private func log(of integration: ShellIntegration) throws -> String {
        String(decoding: try Data(contentsOf: integration.restoreLog), as: UTF8.self)
    }

    private func runSessionHook(of integration: ShellIntegration) throws {
        let hook = Process()
        hook.executableURL = integration.shimDirectory.appendingPathComponent("ttyrant-session")
        hook.arguments = ["end"]
        hook.environment = ["PATH": "/usr/bin:/bin"]
        hook.standardInput = FileHandle.nullDevice
        try hook.run()
        hook.waitUntilExit()
        #expect(hook.terminationStatus == 0)
    }

    @Test(arguments: [
        (8, "three\n"),  // The limit falls inside a line, which goes.
        (10, "two\nthree\n"),  // It falls right where a line starts.
        (13, "two\nthree\n"),  // One byte short of everything.
    ])
    func aLongLogKeepsItsNewestWholeLines(limit: Int, kept: String) throws {
        let integration = try integration(log: "one\ntwo\nthree\n")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        #expect(integration.trimRestoreLog(to: limit))
        #expect(try log(of: integration) == kept)
    }

    @Test func aLogWithinTheLimitIsLeftAlone() throws {
        let integration = try integration(log: "one\ntwo\n")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        #expect(!integration.trimRestoreLog(to: 8))
        #expect(!integration.trimRestoreLog())
        #expect(try log(of: integration) == "one\ntwo\n")
    }

    @Test func aMissingLogIsNotCreated() throws {
        let integration = try integration(log: "")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        try FileManager.default.removeItem(at: integration.restoreLog)
        #expect(!integration.trimRestoreLog())
        #expect(!FileManager.default.fileExists(atPath: integration.restoreLog.path))
    }

    @Test func linesWrittenAfterATrimLandInTheLog() throws {
        let integration = try integration(log: "one\ntwo\nthree\n")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        // As a hook that opened the log before the trim and writes after it.
        let early = FileHandle(
            fileDescriptor: open(integration.restoreLog.path, O_WRONLY | O_APPEND), closeOnDealloc: true)
        #expect(integration.trimRestoreLog(to: 6))
        try early.write(contentsOf: Data("early\n".utf8))
        integration.appendToRestoreLog("app\n")
        try runSessionHook(of: integration)

        let lines = try log(of: integration).split(separator: "\n")
        #expect(lines.prefix(3) == ["three", "early", "app"])
        #expect(lines.count == 4)
        #expect(lines.last?.hasSuffix("hook end pane=none") == true)
    }

    @Test func aHookLineWrittenDuringATrimIsKept() throws {
        let integration = try integration(log: "one\ntwo\nthree\n")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        var failure: (any Error)?
        integration.trimRestoreLog(to: 6) {
            do { try runSessionHook(of: integration) } catch { failure = error }
        }
        #expect(failure == nil)
        let lines = try log(of: integration).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.first == "three")
        #expect(lines.last?.hasSuffix("hook end pane=none") == true)
    }

    @Test func linesFromManyThreadsSurviveTrimsWhole() throws {
        let integration = try integration(log: "")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        let padding = String(repeating: "x", count: 40)
        DispatchQueue.concurrentPerform(iterations: 2000) { index in
            integration.appendToRestoreLog("\(10000 + index) \(padding)\n")
            if index % 50 == 0 { integration.trimRestoreLog(to: 20_000) }
        }
        integration.appendToRestoreLog("99999 \(padding)\n")
        integration.trimRestoreLog(to: 20_000)

        let lines = try log(of: integration).split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        // Each line is 47 bytes, so this many fit; a lost or torn one would show.
        #expect(lines.count == 20_000 / 47)
        #expect(lines.allSatisfy { $0.count == 46 && $0.hasSuffix(" " + padding) })
        #expect(Set(lines).count == lines.count)
        #expect(lines.last?.hasPrefix("99999") == true)
    }

    @Test func appendsFromManyThreadsAllLand() throws {
        let integration = try integration(log: "")
        defer { try? FileManager.default.removeItem(at: integration.root) }
        DispatchQueue.concurrentPerform(iterations: 1000) { integration.appendToRestoreLog("\($0)\n") }
        let lines = try log(of: integration).split(separator: "\n").compactMap { Int($0) }
        #expect(lines.sorted() == Array(0..<1000))
    }
}
