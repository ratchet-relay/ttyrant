import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct GitMonitorTests {
    private func wait(until done: () -> Bool) async -> Bool {
        await waitUntil(done)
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

    /// A working tree may lie inside another: the outer one's branch is not
    /// shown for it while git is asked, but its status stays for the Git
    /// panel. A plain folder keeps both.
    @Test func aWorkingTreeInsideAnotherDoesNotBorrowItsStatus() async throws {
        let base = try realTemporaryDirectory().appendingPathComponent("ttyrant-monitor-\(UUID().uuidString)")
        let outer = base.appendingPathComponent("outer").path
        let plain = outer + "/Sources", inner = outer + "/inner"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: inner + "/deep", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try #require(await git(["init", "--quiet", "--initial-branch=trunk"], in: outer) != nil)
        try #require(await git(["init", "--quiet", "--initial-branch=side"], in: inner) != nil)

        let monitor = GitMonitor()
        monitor.track(directory: outer)
        #expect(await wait { monitor.status?.branch == "trunk" })
        monitor.track(directory: plain)
        #expect(monitor.branch == "trunk")
        monitor.track(directory: inner + "/deep")
        #expect(monitor.branch == nil)
        #expect(monitor.status?.branch == "trunk")
        // Back before git has answered.
        monitor.track(directory: plain)
        #expect(monitor.branch == "trunk")
        monitor.track(directory: inner + "/deep")
        #expect(await wait { monitor.branch == "side" })
        #expect(monitor.status?.branch == "side")
        monitor.stop()
    }

    /// Any program can report such a folder. On a thread of its own, so that
    /// a look that never ends fails the test and does not hang the suite.
    @Test func aFolderThatLeadsOutOfItsRepositoryIsLookedAtAndLeft() {
        for (directory, isInside) in [("/repo/..", false), ("/repo/a/../../b", false), ("/repo", true), ("/repo//a/", true)] {
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var answer: Bool?
            Thread.detachNewThread {
                answer = GitMonitor.isInWorkingTree(directory, root: "/repo")
                done.signal()
            }
            guard done.wait(timeout: .now() + 5) == .success else {
                Issue.record("\(directory) is still being looked at")
                continue
            }
            #expect(answer == isInside, "\(directory)")
        }
    }
}
