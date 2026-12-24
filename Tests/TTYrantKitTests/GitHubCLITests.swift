import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitHubCLITests {
    /// A folder with a `gh` that runs `script`; none when it is nil.
    private func cli(_ script: String?) throws -> GitHubCLI {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let script {
            let tool = folder.appendingPathComponent("gh")
            try "#!/bin/sh\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        return GitHubCLI(places: [folder.path])
    }

    private func standing(_ script: String?) throws -> GitHubCLI.Standing {
        let cli = try cli(script)
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        return cli.standing()
    }

    /// The exit codes and messages are those of `gh` 2.108.0.
    @Test func tellsHowTheToolStands() throws {
        #expect(try standing(nil) == .missing)
        #expect(try standing("exit 0") == .ready)
        #expect(try standing("echo 'To get started with GitHub CLI, please run:  gh auth login' >&2; exit 4") == .signedOut)
        #expect(try standing("echo 'gh: Bad credentials (HTTP 401)' >&2; exit 1") == .signedOut)
        // No network is not a reason to tell the user to sign in.
        #expect(try standing("echo 'error connecting to api.github.com' >&2; exit 1") == .unreachable)
    }

    @Test func givesTheTokenItIsSignedInWith() throws {
        func token(_ script: String?) throws -> String? {
            let cli = try cli(script)
            defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
            return cli.token()
        }
        #expect(try token(#"[ "$*" = "auth token --hostname github.com" ] && echo secret"#) == "secret")
        #expect(try token("echo 'no oauth token found for github.com' >&2; exit 1") == nil)
        #expect(try token("exit 0") == nil)
        #expect(try token(nil) == nil)
    }

    @Test func onlyWhatACommandPutsRightHasARemedy() {
        #expect(GitHubCLI.Standing.missing.remedy == "brew install gh")
        #expect(GitHubCLI.Standing.signedOut.remedy == "gh auth login")
        #expect(GitHubCLI.Standing.ready.remedy == nil)
        #expect(GitHubCLI.Standing.unreachable.remedy == nil)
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
        #expect(!PullRequest.isLikely(branch: "work", in: repo.path))
        try git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")

        #expect(PullRequest.isLikely(branch: "work", in: repo.path))
        #expect(!PullRequest.isLikely(branch: "main", in: repo.path))
        #expect(!PullRequest.isLikely(branch: "unpushed", in: repo.path))
        try git("remote", "set-url", "origin", "https://github.com/o/r")
        #expect(PullRequest.isLikely(branch: "work", in: repo.path))
        try git("remote", "set-url", "origin", "https://gitlab.com/o/r")
        #expect(!PullRequest.isLikely(branch: "work", in: repo.path))
    }
}
