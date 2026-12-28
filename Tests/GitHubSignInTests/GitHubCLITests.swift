import Foundation
import os
import Testing
@testable import github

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
        #expect(cli.token() == nil)
        try Data().write(to: URL(fileURLWithPath: gh + ".go"))
        try waitFor(gh + ".done")
    }

    /// One that hangs is the only one: nobody starts another beside it.
    @Test func onesThatHangDoNotPileUp() throws {
        let cli = try cli(Self.hangs, patience: 0.5)
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        for _ in 0..<5 { #expect(cli.token() == nil) }
        // On a busy Mac the one that was started may not have got to say so yet.
        try waitFor(cli.places[0] + "/gh.started")
        #expect(started(cli) == 1)
    }

    @Test func itIsAskedAgainOnceOneThatHungHasEnded() throws {
        let cli = try cli(#"while [ -e "$0" ] && [ ! -e "$0.go" ]; do sleep 0.05; done; echo yes"#, patience: 0.3)
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        #expect(cli.token() == nil)
        try Data().write(to: URL(fileURLWithPath: cli.places[0] + "/gh.go"))
        let end = ContinuousClock.now + .seconds(60)
        while cli.token() != "yes" {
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

    /// A plugin that is stopping waits for a `gh` nobody waits for any more: killed with the
    /// plugin while it renews its own token, it could lose the user's sign-in.
    @Test func stoppingWaitsForOneThatStillRuns() throws {
        let cli = try cli(#"while [ -e "$0" ] && [ ! -e "$0.go" ]; do sleep 0.05; done; touch "$0.done""#, patience: 0.2)
        let gh = cli.places[0] + "/gh"
        defer { try? FileManager.default.removeItem(atPath: cli.places[0]) }
        #expect(cli.token() == nil)
        let isFinished = OSAllocatedUnfairLock(initialState: false)
        let finishing = DispatchGroup()
        finishing.enter()
        Thread.detachNewThread {
            cli.finish()
            isFinished.withLock { $0 = true }
            finishing.leave()
        }
        usleep(300_000)
        #expect(!isFinished.withLock { $0 })
        try Data().write(to: URL(fileURLWithPath: gh + ".go"))
        finishing.wait()
        #expect(FileManager.default.fileExists(atPath: gh + ".done"))
        // With none running there is nothing to wait for.
        cli.finish()
    }
}
