import Foundation
import os
import Testing
@testable import TTYrantKit

@Suite struct GitHubCLITests {
    /// A folder with a `gh` that runs `script`; none when it is nil.
    private func cli(_ script: String?, patience: Double = 10) throws -> GitHubCLI {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let script {
            let tool = folder.appendingPathComponent("gh")
            try "#!/bin/sh\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        return GitHubCLI(places: [folder.path], patience: patience)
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

    /// Runs until the test removes its folder, and notes that it was started.
    private static let hangs = #"echo >> "$0.started"; while [ -e "$0" ]; do sleep 0.05; done"#

    private func started(_ cli: GitHubCLI) -> Int {
        (try? String(contentsOfFile: cli.places[0] + "/gh.started", encoding: .utf8))?.count ?? 0
    }

    private func waitFor(_ path: String) throws {
        let end = ContinuousClock.now + .seconds(60)
        while !FileManager.default.fileExists(atPath: path) {
            try #require(.now < end, "\(path) never came")
            usleep(20_000)
        }
    }

    /// Cut short, it could lose the user's sign-in. It prints more than a
    /// pipe holds once nobody waits, so it ends only if that is still read.
    @Test func aSlowOneIsLeftToFinish() throws {
        let cli = try cli(#"while [ -e "$0" ] && [ ! -e "$0.go" ]; do sleep 0.05; done; head -c 300000 /dev/zero && touch "$0.done""#, patience: 0.2)
        let gh = cli.places[0] + "/gh"
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        #expect(cli.run(["pr"], in: "/") == nil)
        #expect(cli.token() == nil)
        try Data().write(to: URL(fileURLWithPath: gh + ".go"))
        try waitFor(gh + ".done")
    }

    @Test func onesThatHangDoNotPileUp() throws {
        let cli = try cli(Self.hangs, patience: 0.5)
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        for _ in 0..<10 { #expect(cli.run(["pr"], in: "/") == nil) }
        #expect(cli.standing() == .unreachable)
        #expect(started(cli) <= 4)
        // The token is asked for all the same, once.
        let before = started(cli)
        for _ in 0..<5 { #expect(cli.token() == nil) }
        #expect(started(cli) <= before + 1)
    }

    @Test func lookupsGoOnOnceThoseThatHungHaveEnded() throws {
        let cli = try cli(#"while [ -e "$0" ] && [ ! -e "$0.go" ]; do sleep 0.05; done; echo yes"#, patience: 2)
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        let hanging = DispatchGroup()
        for _ in 0..<4 {
            hanging.enter()
            Thread.detachNewThread {
                _ = cli.run(["pr"], in: "/")
                hanging.leave()
            }
        }
        #expect(cli.token() == nil)
        hanging.wait()
        #expect(cli.run(["pr"], in: "/") == nil)
        try Data().write(to: URL(fileURLWithPath: cli.places[0] + "/gh.go"))
        let end = ContinuousClock.now + .seconds(60)
        while cli.run(["pr"], in: "/") == nil || cli.token() != "yes" {
            try #require(.now < end)
            usleep(20_000)
        }
    }

    @Test func allWhoWantTheTokenShareOne() throws {
        let cli = try cli(#"echo >> "$0.started"; while [ -e "$0" ] && [ ! -e "$0.go" ]; do sleep 0.05; done; echo secret"#, patience: 60)
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        let tokens = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let asking = DispatchGroup()
        for _ in 0..<8 {
            asking.enter()
            Thread.detachNewThread {
                let token = cli.token()
                tokens.withLock { $0.append(token) }
                asking.leave()
            }
        }
        try waitFor(cli.places[0] + "/gh.started")
        // Time for all to have asked.
        usleep(500_000)
        try Data().write(to: URL(fileURLWithPath: cli.places[0] + "/gh.go"))
        asking.wait()
        #expect(tokens.withLock { $0 } == Array(repeating: "secret", count: 8))
        #expect(started(cli) == 1)
        // What it printed is not kept.
        #expect(cli.token() == "secret")
        #expect(started(cli) == 2)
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
