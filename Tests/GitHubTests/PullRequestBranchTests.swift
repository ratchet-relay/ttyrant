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

    // MARK: A name used again

    private static let now = Date()

    private func commit(_ message: String) throws {
        try git("-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "--quiet", "--allow-empty", "-m", message)
    }

    private func head(of branch: String) throws -> String {
        String(decoding: try #require(Git.run(["rev-parse", branch], in: repo)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One that ended an hour from now, or an hour ago, by when the branches here were made.
    private func ended(_ number: Int, _ state: String = "MERGED", before: Bool, commit: String = "0123") -> String {
        FakeGitHub.pull(number, state, with: [
            "closedAt": "\"\((Self.now + (before ? -3600 : 3600)).ISO8601Format())\"", "headRefOid": "\"\(commit)\"",
        ])
    }

    @Test(arguments: ["MERGED", "CLOSED"]) func aNewBranchDoesNotHaveThePullRequestOfAnOldOne(_ state: String) async throws {
        try remote("origin", "https://github.com/o/r.git")
        #expect(try await find([ended(9, state, before: true)]) == nil)
        // Work on it changes nothing, nor does a push.
        try git("checkout", "--quiet", "feature")
        try commit("b")
        try push(to: "origin")
        #expect(try await find([ended(9, state, before: true)]) == nil)
        // Its own goes before the old one, and an open one is always its own.
        #expect(try await find([ended(9, state, before: true), ended(8, before: false)]) == 8)
        #expect(try await find([ended(9, state, before: true), FakeGitHub.pull(8)]) == 8)
    }

    /// As in a worktree made with `-B`, or a branch that is given the name later.
    @Test func aBranchStartedAgainOrRenamedIsNew() async throws {
        try remote("origin", "https://github.com/o/r.git")
        try git("branch", "--force", "feature", "main")
        #expect(place?.start?.commit == (try head(of: "main")))
        #expect(try await find([ended(9, before: true)]) == nil)
        try git("branch", "-m", "feature", "other")
        try git("branch", "-m", "other", "feature")
        #expect(place?.start != nil)
        #expect(try await find([ended(9, before: true)]) == nil)
    }

    /// The local branch has neither the last commit, when it is behind, nor the one on main, after a squash.
    @Test(arguments: ["MERGED", "CLOSED"]) func aBranchKeepsItsPullRequestOnceItEnds(_ state: String) async throws {
        try remote("origin", "https://github.com/o/r.git")
        try push(to: "origin")
        #expect(try await find([ended(9, state, before: false)]) == 9)
    }

    @Test func aBranchCheckedOutAgainHasItsPullRequest() async throws {
        try remote("origin", "https://github.com/o/r.git")
        try git("checkout", "--quiet", "feature")
        try commit("b")
        try push(to: "origin")
        let last = try head(of: "feature")
        try git("checkout", "--quiet", "main")
        // From its last commit.
        try git("branch", "--quiet", "-D", "feature")
        try git("branch", "feature", last)
        #expect(try await find([ended(9, before: true, commit: last)]) == 9)
        #expect(try await find([ended(9, before: true)]) == nil)
        // From the one on GitHub, as last fetched: behind it.
        try git("branch", "--quiet", "-D", "feature")
        try git("checkout", "--quiet", "feature")
        #expect(try await find([ended(9, before: true)]) == 9)
        try git("checkout", "--quiet", "main")
        try git("branch", "--quiet", "-D", "feature")
        try git("branch", "feature", "origin/feature")
        #expect(try await find([ended(9, before: true)]) == 9)
    }

    /// However git was told of the one on GitHub, which `git branch -a` lists with `remotes/`.
    @Test(arguments: ["origin/feature", "remotes/origin/feature", "refs/remotes/origin/feature"])
    func aBranchMadeFromTheOneOnGitHubMayBeBehind(_ source: String) async throws {
        try remote("origin", "https://github.com/o/r.git")
        try push(to: "origin")
        try git("branch", "--quiet", "-D", "feature")
        try git("branch", "feature", source)
        #expect(try await find([ended(9, before: true)]) == 9)
    }

    /// Its name on GitHub is still the one it was pushed by.
    @Test func aNewNameOnlyHereDoesNotMakeABranchNew() async throws {
        try remote("origin", "https://github.com/o/r.git")
        try git("config", "push.default", "upstream")
        try git("branch", "--quiet", "-D", "feature")
        try git("update-ref", "refs/remotes/origin/old", "main")
        try git("branch", "old", "origin/old")
        try push("old", to: "origin")
        try git("branch", "-m", "old", "feature")
        #expect(place?.head == .branch("old", owner: nil))
        #expect(try await find([ended(9, before: true)]) == 9)
    }

    @Test func withoutAReflogTheNameIsEnough() async throws {
        try remote("origin", "https://github.com/o/r.git")
        try git("reflog", "expire", "--expire=all", "refs/heads/feature")
        #expect(place != nil)
        #expect(place?.start == nil)
        #expect(try await find([ended(9, before: true)]) == 9)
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
