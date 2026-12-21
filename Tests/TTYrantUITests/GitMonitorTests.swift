import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct GitMonitorTests {
    /// Waits, with the main queue running, until something is true.
    private func wait(seconds: Double = 10, until done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    @Test func reportsARepositoryAndFollowsChangesInIt() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-monitor-\(UUID().uuidString)")
        let repo = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try #require(await git(["init", "--quiet", "--initial-branch=trunk"], in: repo.path) != nil)

        let monitor = GitMonitor()
        var changes = 0
        monitor.onChange = { changes += 1 }
        monitor.track(directory: repo.path)
        #expect(await wait { monitor.status != nil })
        #expect(monitor.status?.branch == "trunk")
        #expect(monitor.status?.files.isEmpty == true)
        #expect(changes == 1)

        // Nobody asks: the watcher sees the new file.
        try Data("new\n".utf8).write(to: repo.appendingPathComponent("loose.txt"))
        #expect(await wait { monitor.status?.untrackedFiles.map(\.path) == ["loose.txt"] })

        // Outside any repository there is nothing to show.
        monitor.track(directory: base.path)
        #expect(await wait { monitor.status == nil })
        monitor.stop()
    }
}
