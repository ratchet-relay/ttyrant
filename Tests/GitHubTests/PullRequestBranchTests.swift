import FakeGitHubAPI
import Foundation
import GitHubAPI
import LocalGit
import os
import PluginKit
import Testing
@testable import github

/// Which pull request a branch has, by the repository's git settings. The
/// answers are those of `gh pr view`, but for the cases that say otherwise.
@Suite final class PullRequestBranchTests {
    private let repo = FileManager.default.temporaryDirectory
        .appendingPathComponent("ttyrant-branch-\(UUID().uuidString)").path
    private let base = GitHubRepository(owner: "o", name: "r")

    init() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try git("init", "--quiet", "--initial-branch=main")
        // Not the settings of whoever runs the tests.
        try git("config", "push.default", "simple")
        try git("config", "remote.pushDefault", "")
        try git("config", "--unset", "remote.pushDefault")
        try git("-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "--quiet", "--allow-empty", "-m", "a")
        try git("branch", "feature")
    }

    deinit { try? FileManager.default.removeItem(atPath: repo) }

    private func git(_ arguments: String...) throws {
        try #require(Git.run(arguments, in: repo) != nil, "git \(arguments.joined(separator: " "))")
    }

    private func remote(_ name: String, _ url: String) throws { try git("remote", "add", name, url) }

    /// As after a `git push -u`.
    private func push(_ branch: String = "feature", to remote: String, as name: String? = nil) throws {
        try git("update-ref", "refs/remotes/\(remote)/\(name ?? branch)", branch)
        try git("config", "branch.\(branch).remote", remote)
        try git("config", "branch.\(branch).merge", "refs/heads/\(name ?? branch)")
    }

    private var place: PullRequestBranch? { PullRequestBranch("feature", in: repo) }

    @Test func aBranchOfTheRepositoryItself() throws {
        #expect(place == nil)
        try remote("origin", "git@github.com:o/r.git")
        // Never pushed with git's own settings for it.
        #expect(place?.base == base)
        #expect(place?.head == .branch("feature", owner: nil))
        try push(to: "origin")
        #expect(place?.head == .branch("feature", owner: nil))
    }

    /// `git worktree add -b feature … origin/main` has it follow main.
    @Test func aBranchThatFollowsTheOneItStartedFrom() throws {
        try remote("origin", "https://github.com/o/r")
        try push(to: "origin", as: "main")
        #expect(place?.head == .branch("feature", owner: nil))
        // `gh` gives up on one that follows a local branch.
        try git("config", "branch.feature.remote", ".")
        #expect(place?.head == .branch("feature", owner: nil))
    }

    @Test func aBranchOfAFork() throws {
        try remote("origin", "git@github.com:me/r.git")
        try remote("upstream", "https://github.com/o/r.git")
        try push(to: "origin")
        #expect(place?.base == base)
        #expect(place?.head == .branch("feature", owner: "me"))

        // Follows upstream, and is pushed to the fork.
        try push(to: "upstream", as: "main")
        try git("config", "remote.pushDefault", "origin")
        #expect(place?.head == .branch("feature", owner: "me"))
        // What the branch says goes first, also a URL.
        try git("config", "branch.feature.pushRemote", "https://github.com/other/r.git")
        #expect(place?.head == .branch("feature", owner: "other"))
    }

    @Test func aBranchWithAnotherNameOnGitHub() throws {
        try remote("origin", "https://github.com/o/r.git")
        try push(to: "origin", as: "someone/fix")
        try git("config", "push.default", "upstream")
        #expect(place?.head == .branch("someone/fix", owner: nil))
        // Before it is fetched too.
        try git("update-ref", "-d", "refs/remotes/origin/someone/fix")
        #expect(place?.head == .branch("someone/fix", owner: nil))
    }

    @Test func theRepositoryChosenWithTheGitHubCLIIsTheBase() throws {
        try remote("origin", "https://github.com/me/r.git")
        try remote("upstream", "https://github.com/o/r.git")
        try push(to: "origin")
        try git("config", "remote.origin.gh-resolved", "base")
        #expect(place?.base == GitHubRepository(owner: "me", name: "r"))
        #expect(place?.head == .branch("feature", owner: nil))
        try git("config", "remote.origin.gh-resolved", "third/r")
        #expect(place?.base == GitHubRepository(owner: "third", name: "r"))
        #expect(place?.head == .branch("feature", owner: "me"))
    }

    @Test func aCheckedOutPullRequestIsKnownByItsNumber() throws {
        try remote("origin", "https://github.com/O/R.git")
        try remote("fork", "https://github.com/me/r.git")
        try git("config", "branch.feature.remote", "origin")
        try git("config", "branch.feature.merge", "refs/pull/12/head")
        #expect(place?.head == .number(12))
        // `gh` would take the number for one of the base's.
        try git("config", "branch.feature.remote", "fork")
        #expect(place == nil)
    }

    @Test func aRemoteElsewhereHasNone() throws {
        try remote("origin", "https://gitlab.example.com/o/r.git")
        #expect(place == nil)
        try remote("upstream", "https://github.com/o/r.git")
        try push(to: "origin")
        #expect(place == nil)
    }

    @Test func aHostIsAskedAboutOnceInAWhile() {
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let hosts = SSHHosts { host in
            asked.withLock { $0.append(host) }
            return host == "work" ? "github.com" : nil
        }
        let start = Date(timeIntervalSince1970: 0)
        for seconds in [0, 60, 299] as [TimeInterval] {
            #expect(hosts.name(of: "work", at: start + seconds) == "github.com")
            // That it has no name is an answer too.
            #expect(hosts.name(of: "other", at: start + seconds) == nil)
        }
        #expect(asked.withLock { $0 } == ["work", "other"])
        #expect(hosts.name(of: "work", at: start + 300) == "github.com")
        #expect(asked.withLock { $0 } == ["work", "other", "work"])
    }

    // MARK: Picking

    private func find(_ pulls: [String]) async throws -> Int? {
        let place = try #require(PullRequestPlace(branch: "feature", in: repo))
        let client = FakeGitHub(pulls: { _ in pulls }).client()
        return try await #require(PullRequestLookup(client: client).look(at: [place])[place]).get()?.number
    }

    private func fork(_ owner: String?) -> [String: String] {
        ["isCrossRepository": "true", "headRepositoryOwner": owner.map { "{\"login\":\"\($0)\"}" } ?? "null"]
    }

    @Test func anotherForksBranchOfTheSameNameIsNotIt() async throws {
        try remote("origin", "https://github.com/o/r.git")
        try push(to: "origin")
        #expect(try await find([]) == nil)
        #expect(try await find([FakeGitHub.pull(9, with: fork("someone")), FakeGitHub.pull(8, with: fork(nil))]) == nil)
        #expect(try await find([FakeGitHub.pull(9, with: fork("someone")), FakeGitHub.pull(5)]) == 5)

        try remote("mine", "https://github.com/Me/r.git")
        try push(to: "mine")
        #expect(try await find([FakeGitHub.pull(9, with: fork("someone")), FakeGitHub.pull(5), FakeGitHub.pull(4, with: fork("me"))]) == 4)
        #expect(try await find([FakeGitHub.pull(9, with: fork("someone")), FakeGitHub.pull(5)]) == nil)
    }

    @Test func anOpenOneGoesBeforeANewerThatHasEnded() async throws {
        try remote("origin", "https://github.com/o/r.git")
        #expect(try await find([FakeGitHub.pull(9, "CLOSED"), FakeGitHub.pull(8), FakeGitHub.pull(7)]) == 8)
        #expect(try await find([FakeGitHub.pull(9, "CLOSED"), FakeGitHub.pull(8, "MERGED")]) == 9)
    }

    @Test func theDefaultBranchHasNone() async throws {
        try remote("origin", "https://github.com/o/r.git")
        try push(to: "origin", as: "main")
        try git("config", "push.default", "upstream")
        #expect(try await find([FakeGitHub.pull(9)]) == nil)
    }

    @Test func aPullRequestIsLikelyForABranchPushedToGitHub() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-likely-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ arguments: String...) throws { try #require(Git.run(arguments, in: repo.path) != nil) }
        try git("init", "--quiet", "--initial-branch=main")
        try git("-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
            "commit", "--quiet", "--allow-empty", "-m", "one")
        try git("remote", "add", "origin", "git@github.com:o/r.git")
        try git("update-ref", "refs/remotes/origin/main", "HEAD")
        try git("update-ref", "refs/remotes/origin/work", "HEAD")
        // The default branch is not known yet: `work` might be it.
        #expect(!PullRequestBranch.isPushed("work", in: repo.path))
        try git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")

        #expect(PullRequestBranch.isPushed("work", in: repo.path))
        #expect(!PullRequestBranch.isPushed("main", in: repo.path))
        #expect(!PullRequestBranch.isPushed("unpushed", in: repo.path))
        try git("remote", "set-url", "origin", "https://github.com/o/r")
        #expect(PullRequestBranch.isPushed("work", in: repo.path))
        try git("remote", "set-url", "origin", "https://gitlab.com/o/r")
        #expect(!PullRequestBranch.isPushed("work", in: repo.path))
    }
}
