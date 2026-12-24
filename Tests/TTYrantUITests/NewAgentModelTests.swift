import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct NewAgentModelTests {
    /// Runs with a directory that holds a repository, `repo`, with a
    /// directory `inner` in it.
    private func withRepository(_ body: (_ base: String) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-new-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("repo/inner"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // As git names it: /private/var, not /var.
        let real = try #require(base.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        try #require(await git(["init", "--quiet"], in: real + "/repo") != nil)
        try #require(
            await git(
                ["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "--quiet", "--allow-empty", "-m", "first"],
                in: real + "/repo") != nil)
        try await body(real)
    }

    private func looked(_ model: NewAgentModel) async throws {
        await waitUntil { !model.isLooking }
        try #require(!model.isLooking)
    }

    @Test func onlyADirectoryInARepositoryOffersABranch() async throws {
        try await withRepository { base in
            let model = NewAgentModel(directory: base)
            #expect(!model.isLooking && model.mainWorktree == nil && model.canCreate)
            model.name(directory: base + "/repo/inner")
            #expect(!model.canCreate, "git has not answered yet")
            try await looked(model)
            #expect(model.mainWorktree == base + "/repo")
            model.name(directory: base)
            #expect(model.mainWorktree == nil)
        }
    }

    @Test func withoutABranchTheAgentStartsInTheDirectory() async throws {
        try await withRepository { base in
            let model = NewAgentModel(directory: base + "/repo/inner")
            var started: [String] = []
            model.onCreate = { started.append("\($0) \($1)") }
            try await looked(model)
            model.create()
            model.wantsNewTab = false
            model.create()
            #expect(started == [base + "/repo/inner true", base + "/repo/inner false"])

            // A branch typed before moving out of the repository counts for nothing.
            model.branch = "one"
            model.name(directory: base)
            model.create()
            #expect(started.last == base + " false")
        }
    }

    @Test func aBranchNamesAndMakesTheWorktree() async throws {
        try await withRepository { base in
            let model = NewAgentModel(directory: base + "/repo/inner")
            var started: [String] = []
            model.onCreate = { directory, _ in started.append(directory) }
            try await looked(model)
            #expect(model.worktree.isEmpty)
            model.branch = "feature/12-do-it"
            #expect(model.worktree == base + "/repo-feature-12-do-it")
            model.create()
            await waitUntil { !model.isWorking }
            #expect(model.problem == nil)
            #expect(started == [base + "/repo-feature-12-do-it"])
            #expect(FileManager.default.fileExists(atPath: base + "/repo-feature-12-do-it/.git"))
        }
    }

    @Test func theUserCanSayWhereTheWorktreeGoes() async throws {
        try await withRepository { base in
            let model = NewAgentModel(directory: base + "/repo")
            try await looked(model)
            model.branch = "one"
            model.choosesWorktree = true
            #expect(model.worktree == base + "/repo-one")
            model.choose(parent: "/trees")
            #expect(model.worktree == "/trees/repo-one")
            model.branch = "two"
            #expect(model.worktree == "/trees/repo-two")
            model.type(worktree: base + "/else")
            model.branch = "three"
            #expect(model.worktree == base + "/else")

            var started: [String] = []
            model.onCreate = { directory, _ in started.append(directory) }
            model.create()
            await waitUntil { !model.isWorking }
            #expect(started == [base + "/else"])

            // Turned off, the branch names it again.
            model.choosesWorktree = false
            #expect(model.worktree == base + "/repo-three")
        }
    }

    /// The fields a repository brings leave the directory's as wide as it was.
    @Test func theFieldsKeepTheirWidthInARepository() async throws {
        try await withRepository { base in
            let model = NewAgentModel(directory: base)
            let window = NewAgentSheet.window(model)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            @MainActor func widths() -> [CGFloat] {
                func fields(_ view: NSView) -> [NSTextField] {
                    ((view as? NSTextField).map { $0.isEditable || !$0.isEnabled ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
                }
                window.layoutIfNeeded()
                return window.contentView.map(fields)?.map(\.frame.width) ?? []
            }
            await waitUntil { widths().count == 1 }
            let alone = try #require(widths().first)
            model.name(directory: base + "/repo")
            try await looked(model)
            await waitUntil { widths().count == 3 }
            let all = widths()
            try #require(all.count == 3)
            #expect(all.allSatisfy { abs($0 - alone) < 60 }, "\(alone) alone, then \(all)")
            #expect(abs(all.min()! - alone) < 1, "\(alone) alone, then \(all)")
        }
    }

    @Test func aMissingDirectoryIsRefused() {
        let model = NewAgentModel(directory: "/no/such/directory")
        model.onCreate = { _, _ in Issue.record("started") }
        model.create()
        #expect(model.problem?.contains("/no/such/directory") == true)
    }

    @Test func aTerminalInUseAlwaysMeansANewTab() {
        let model = NewAgentModel(directory: "/", needsNewTab: "Claude is running.")
        var started: [String] = []
        model.onCreate = { started.append("\($0) \($1)") }
        model.wantsNewTab = false
        #expect(model.opensNewTab)
        model.create()
        #expect(started == ["/ true"])
    }

    @Test func thePanelTakesOneDirectoryAndNoFile() {
        let panel = FileChooser.directoryPanel("Choose.", startingIn: "/tmp")
        #expect(panel.canChooseDirectories && !panel.canChooseFiles && !panel.allowsMultipleSelection)
    }
}
