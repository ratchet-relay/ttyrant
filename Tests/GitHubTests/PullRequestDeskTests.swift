import FakeGitHubAPI
import Foundation
import LocalGit
import os
import PluginKit
import Testing
@testable import GitHubAPI
@testable import github

/// What the plugin asks GitHub for when something happens in the app, and what it tells of it.
@Suite(.timeLimit(.minutes(2))) final class PullRequestDeskTests {
    private let url = "https://github.com/o/r/pull/7"
    private let told = OSAllocatedUnfairLock(initialState: [(cause: String?, update: PullRequestUpdate)]())
    private let state = OSAllocatedUnfairLock(initialState: "OPEN")
    private let budget = GitHubBudget()
    private let gitHub: FakeGitHub
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-desk-\(UUID().uuidString)")

    init() {
        gitHub = FakeGitHub(pulls: { [state] _ in [FakeGitHub.pull(7, state.withLock { $0 })] })
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// To ask only when something happens.
    private func rules(_ change: (inout PullRequestDesk.Rules) -> Void = { _ in }) -> PullRequestDesk.Rules {
        var pace = PullRequestMonitor.Pace()
        (pace.active, pace.settled, pace.background, pace.rare, pace.retry) = (600, 600, 600, 600, 600)
        (pace.gathering, pace.afterPush) = (0.1, [])
        var rules = PullRequestDesk.Rules(pace: pace)
        change(&rules)
        return rules
    }

    /// One that asks only when something happens.
    private func desk(
        token: @escaping @Sendable () -> String? = { "token" }, rules change: (inout PullRequestDesk.Rules) -> Void = { _ in }
    ) -> PullRequestDesk {
        PullRequestDesk(client: gitHub.client(budget: budget, token: token), rules: rules(change)) { [told] update in
            guard let read = try? PullRequestUpdate(update.content), update.role == "pulls" else { return }
            told.withLock { $0.append((update.cause, read)) }
        }
    }

    private func context(pulls: [String] = [], awaited: [String] = [], folders: [PluginContext.Folder] = []) -> PluginContext {
        var context = PluginContext()
        context.agents = [.init(id: "p", session: "s", state: .working, folders: folders, pulls: pulls, awaitedPulls: awaited)]
        return context
    }

    private var report: PullRequestReport? { told.withLock { $0.last { $0.update.report != nil }?.update.report } }

    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<3000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    /// Time for a query that should not be sent. With too little, this finds no fault; it never finds one
    /// that is not there. For one that should be sent, `wait` for it.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }

    @Test func whatIsListedIsToldOfAndOthersAreLeftAlone() async throws {
        let desk = desk()
        await desk.take(context(pulls: [url, "https://gitlab.com/o/r/-/merge_requests/3"]))
        try await wait { report?.pulls[url] != nil }
        let answer = try #require(report?.pulls[url])
        #expect(answer.pull?.number == 7 && answer.pull?.state == .open)
        #expect(answer.trouble == nil && answer.checked != nil)
        #expect(answer.owner == "o" && answer.repository == "o/r")
        #expect(report?.pulls.count == 1)
        #expect(gitHub.requests.count == 1)
    }

    /// Issue 601: the end of a turn is one request, and what happens with it is in it.
    @Test func aTurnsEndIsOneRequest() async throws {
        let desk = desk()
        await desk.take(context(pulls: [url]))
        try await wait { report?.pulls[url] != nil }
        let count = gitHub.requests.count
        // Nothing is sent before all of it has happened, however long a busy machine takes.
        await desk.set(rules { $0.pace.gathering = 600 })
        for name in [PluginEvent.Name.turnEnded, .agentIdle, .appActivated] {
            await desk.take(PluginEvent(name, agent: "p", session: "s"))
        }
        await desk.take(context(pulls: [url], awaited: [url]))
        await desk.set(rules())
        try await wait { gitHub.requests.count > count }
        try await settle()
        #expect(gitHub.requests.count == count + 1)
        // What says nothing of a pull request asks for nothing.
        for name in [PluginEvent.Name.promptSent, .branchChanged, .sessionEnded, .appDeactivated] {
            await desk.take(PluginEvent(name, agent: "p", session: "s"))
        }
        try await settle()
        #expect(gitHub.requests.count == count + 1)
    }

    @Test func aCommandThatOpensOneIsToldWithItsCause() async throws {
        let desk = desk()
        await desk.take(context())
        func run(_ command: String, _ outcome: PluginEvent.Outcome = .finished) async -> String {
            var event = PluginEvent(.commandFinished, agent: "p", session: "s")
            (event.command, event.output, event.outcome) = (command, "\(url)\n", outcome)
            await desk.take(event)
            return event.id
        }
        _ = await run("gh pr view 7")
        _ = await run("gh pr create --fill", .failed)
        #expect(told.withLock { $0.allSatisfy { $0.update.opened == nil } })
        let id = await run("git push && gh pr create --fill")
        let opened = told.withLock { $0.filter { $0.update.opened != nil } }
        #expect(opened.map(\.cause) == [id])
        #expect(opened.map(\.update.opened) == [[url]])
    }

    /// `gh` names the one there is, and Claude Code has a command's errors among what it printed.
    @Test func oneThatWasThereAlreadyIsNotToldAsOpened() async throws {
        let desk = desk()
        await desk.take(context())
        var event = PluginEvent(.commandFinished, agent: "p", session: "s")
        event.command = "gh pr create --fill || true"
        event.outcome = .finished
        let there = "a pull request for branch \"b\" into branch \"main\" already exists:\n"
        event.output = there + url
        await desk.take(event)
        #expect(told.withLock { $0.allSatisfy { $0.update.opened == nil } })
        // Another that the same command did open is told.
        let new = "https://github.com/o/r/pull/8"
        event.output = there + url + "\n" + new + "\n"
        await desk.take(event)
        #expect(told.withLock { $0.compactMap(\.update.opened) } == [[new]])
    }

    @Test func aBranchIsLookedUpWhereItsGitSays() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func git(_ arguments: String...) throws { try #require(Git.run(arguments, in: folder.path) != nil) }
        try git("init", "--quiet", "--initial-branch=main")
        try git("-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "--quiet",
            "--allow-empty", "-m", "one")
        try git("remote", "add", "origin", "https://github.com/o/r.git")
        for branch in ["main", "work"] { try git("update-ref", "refs/remotes/origin/\(branch)", "HEAD") }
        try git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")

        let desk = desk()
        await desk.take(context(folders: [
            .init(path: folder.path, branch: "work", isDefaultBranch: false, isWorktree: false),
            .init(path: "/elsewhere", branch: "main", isDefaultBranch: true, isWorktree: false),
        ]))
        try await wait { report?.branches.first?.answer != nil }
        let branch = try #require(report?.branches.first)
        #expect(report?.branches.count == 1)
        #expect(branch.folder == folder.path && branch.name == "work" && branch.isPushed)
        #expect(branch.answer?.pull?.url == url)
        // Listed by its URL since, it takes no other question.
        let count = gitHub.requests.count
        await desk.take(context(pulls: [url], folders: [
            .init(path: folder.path, branch: "work", isDefaultBranch: false, isWorktree: false)
        ]))
        #expect(report?.pulls[url]?.pull?.number == 7)
        try await settle()
        #expect(gitHub.requests.count == count)
    }

    /// Issue 681: a command that runs a script does not say that it opens one.
    @Test func oneAScriptOpenedIsToldWhenItIsNewAndOnABranchOfTheSession() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func git(_ arguments: String...) throws { try #require(Git.run(arguments, in: folder.path) != nil) }
        try git("init", "--quiet", "--initial-branch=work")
        try git("remote", "add", "origin", "https://github.com/o/r.git")
        let now = Date()
        let gitHub = FakeGitHub(pulls: { variables in
            let made = { (seconds: Double) in "\"\((now + seconds).ISO8601Format())\"" }
            return switch variables["number"] {
            case "7": [FakeGitHub.pull(7, with: ["createdAt": made(-30), "headRefName": "\"work\""])]
            case "8": [FakeGitHub.pull(8, with: ["createdAt": made(-3600), "headRefName": "\"work\""])]
            case "9": [FakeGitHub.pull(9, with: ["createdAt": made(-30), "headRefName": "\"other\""])]
            case "10": [FakeGitHub.pull(10, with: [
                "createdAt": made(-30), "headRefName": "\"work\"", "isCrossRepository": "true",
                "headRepositoryOwner": "{\"login\":\"fork\"}",
            ])]
            default: []
            }
        })
        let desk = PullRequestDesk(client: gitHub.client()) { [told] update in
            guard let read = try? PullRequestUpdate(update.content) else { return }
            told.withLock { $0.append((update.cause, read)) }
        }
        await desk.take(context(folders: [.init(path: folder.path, branch: "work")]))
        func run(began: Double?, session: String = "s", _ outcome: PluginEvent.Outcome = .finished) async -> String {
            var event = PluginEvent(.commandFinished, agent: "p", session: session, at: now)
            (event.command, event.outcome, event.began) = ("./ship.sh", outcome, began.map { now.timeIntervalSince1970 + $0 })
            event.output = (7...10).map { "https://github.com/o/r/pull/\($0)" }.joined(separator: "\n") + "\nhttps://github.com/x/y/pull/7"
            await desk.take(event)
            return event.id
        }
        func opened() -> [(cause: String?, update: PullRequestUpdate)] { told.withLock { $0.filter { $0.update.opened != nil } } }
        // It was there before the command ran, that is not known, or another session's command printed it.
        _ = await run(began: -10)
        _ = await run(began: nil)
        _ = await run(began: -60, session: "another")
        try await settle()
        #expect(opened().isEmpty)
        // A script may open one and fail at something after it.
        for outcome in [PluginEvent.Outcome.finished, .failed] {
            told.withLock { $0 = [] }
            let id = await run(began: -60, outcome)
            try await wait { !opened().isEmpty }
            #expect(opened().map(\.cause) == [id])
            #expect(opened().map(\.update.opened) == [[url]])
        }
        #expect(!gitHub.requests.contains { $0.parts.contains { $0["owner"] == "x" } })
    }

    /// The app last saw the folder on its default branch, and the remote has a name from before the
    /// repository was moved: neither is as it was when the script opened its pull request.
    @Test func oneAScriptOpenedIsFoundOnABranchItMadeAndInARepositoryThatWasMoved() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func git(_ arguments: String...) throws { try #require(Git.run(arguments, in: folder.path) != nil) }
        try git("init", "--quiet", "--initial-branch=work")
        try git("remote", "add", "origin", "https://github.com/old/r.git")
        let now = Date()
        let gitHub = FakeGitHub { request in
            FakeGitHub.batch(request) { variables in
                guard variables["number"] != nil else { return "{\"nameWithOwner\":\"o/r\"}" }
                let pull = FakeGitHub.pull(7, with: ["createdAt": "\"\((now - 30).ISO8601Format())\"", "headRefName": "\"work\""])
                return "{\"pullRequest\":\(pull)}"
            }
        }
        let desk = PullRequestDesk(client: gitHub.client()) { [told] update in
            guard let read = try? PullRequestUpdate(update.content) else { return }
            told.withLock { $0.append((update.cause, read)) }
        }
        await desk.take(context(folders: [.init(path: folder.path, branch: "main", isDefaultBranch: true)]))
        var event = PluginEvent(.commandFinished, agent: "p", session: "s", at: now)
        (event.command, event.outcome, event.output) = ("./ship.sh", .finished, url)
        event.began = now.timeIntervalSince1970 - 60
        await desk.take(event)
        try await wait { told.withLock { $0.contains { $0.update.opened != nil } } }
        #expect(told.withLock { $0.compactMap(\.update.opened) } == [[url]])
    }

    @Test func aCheckReturnsOnceGitHubWasAsked() async throws {
        let desk = desk()
        await desk.take(context(pulls: [url]))
        try await wait { report?.pulls[url] != nil }
        state.withLock { $0 = "MERGED" }
        try await desk.check(agent: "p")
        #expect(report?.pulls[url]?.pull?.state == .merged)

        let api = try #require(URL(string: "https://api.github.com"))
        let response = try #require(HTTPURLResponse(
            url: api, statusCode: 403, httpVersion: nil,
            headerFields: ["Retry-After": "600"]))
        budget.note(response, isLimited: true, at: Date())
        let count = gitHub.requests.count
        try await desk.check(agent: "p")
        #expect(gitHub.requests.count == count)
        #expect(report?.limitedUntil.map { $0 > Date() } == true)
        await desk.accountsChanged()
        #expect(report?.limitedUntil == nil)
    }

    @Test func signingInIsNoticed() async throws {
        let token = OSAllocatedUnfairLock<String?>(initialState: nil)
        let desk = desk { token.withLock { $0 } }
        await desk.take(context(pulls: [url]))
        try await wait { report?.pulls[url]?.trouble != nil }
        #expect(report?.pulls[url]?.trouble?.kind == .signedOut)
        token.withLock { $0 = "token" }
        await desk.accountsChanged()
        try await wait { report?.pulls[url]?.pull != nil }
        #expect(report?.pulls[url]?.trouble == nil)
    }

    // MARK: What the user has set

    @Test func whatAgentsDoIsNoReasonToLookWhenTheUserSaysSo() async throws {
        let desk = desk(rules: { $0.followsAgents = false })
        await desk.take(context(pulls: [url]))
        try await wait { report?.pulls[url] != nil }
        let count = gitHub.requests.count
        for name in [PluginEvent.Name.sessionStarted, .turnEnded, .agentIdle] {
            await desk.take(PluginEvent(name, agent: "p", session: "s"))
        }
        await desk.take(context(pulls: [url], awaited: [url]))
        try await settle()
        #expect(gitHub.requests.count == count)
        try await desk.check(agent: "p")
        #expect(gitHub.requests.count == count + 1)
    }

    @Test func checkNowWorksWithEverythingElseOff() async throws {
        let desk = desk(rules: { $0.pace.isAutomatic = false })
        await desk.take(context(pulls: [url]))
        await desk.take(PluginEvent(.turnEnded, agent: "p", session: "s"))
        try await settle()
        #expect(gitHub.requests.isEmpty)
        try await desk.check(agent: "p")
        #expect(gitHub.requests.count == 1)
        #expect(report?.pulls[url]?.pull?.number == 7)
    }
}
