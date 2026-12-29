import FakeGitHubAPI
import Foundation
import os
import PluginKit
import Testing
@testable import github
@testable import TTYrantKit
@testable import TTYrantUI

/// What an idle session's waiting hook is answered, with a GitHub of our own.
///
/// The time limit is for a hook never hung up on. It is far more than the
/// tests need, as it counts their wait too: every UI test waits its turn on
/// the main thread, which on a busy machine can take over a minute.
@MainActor
@Suite(.timeLimit(.minutes(5))) final class PullRequestWatchTests {
    private let state = OSAllocatedUnfairLock(initialState: "OPEN")
    private let url = "https://github.com/o/r/pull/7"
    private var agents = AgentRoster()

    /// As the plugin does when an agent becomes idle.
    private var askAnew: () -> Void = {}

    /// What one watch was last told. Not shared by a test's watches: an answer
    /// on its way to the first could come after the second's own and replace
    /// it, and the second would wait for ever.
    @MainActor private final class Answers {
        var byURL: [String: PullRequestReport.Answer] = [:]

        func take(_ found: [PullRequestPlace: PullRequestMonitor.Answer]) {
            for case (.url(let url), let answer) in found {
                byURL[url] = .init(pull: answer.pull, asked: answer.asked, checked: answer.checked)
            }
        }
    }

    private func gitHub(says state: String) { self.state.withLock { $0 = state } }

    private func watch(defaults: UserDefaults? = nil) -> PullRequestWatch {
        let gitHub = FakeGitHub(pulls: { [state] _ in [FakeGitHub.pull(7, state.withLock { $0 }, title: "Do as I say")] })
        let watch = PullRequestWatch(defaults: defaults)
        watch.grace = 0
        watch.agent = { [weak self] in self?.agents[$0] }
        let answers = Answers()
        var pace = PullRequestMonitor.Pace()
        pace.settled = 0.05
        pace.gathering = 0
        let monitor = PullRequestMonitor(client: gitHub.client(), pace: pace) { [weak watch] found in
            await answers.take(found)
            await watch?.answered()
        }
        monitor.track([.url(url)])
        watch.answer = { answers.byURL[$0] }
        askAnew = { [url] in monitor.refresh([.url(url)]) }
        watch.onChange = { [weak self] in self?.askAnew() }
        watch.isOn = true
        return watch
    }

    private func apply(_ json: String) throws {
        agents.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
    }

    /// A session whose turn has ended, having opened the pull request.
    private func finishATurn(opening: Bool = true) throws {
        try apply(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"go","session_id":"s"}"#)
        if opening { agents.note(opened: [url], session: "s", turn: nil, paneID: "p") }
        try apply(#"{"hook_event_name":"Stop","session_id":"s"}"#)
    }

    /// Our end of a hook's connection, and what it hears.
    private func hook() throws -> (reply: AgentReply, end: FileHandle) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        var on: Int32 = 1
        setsockopt(ends[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return (AgentReply(connection: ends[0]), FileHandle(fileDescriptor: ends[1], closeOnDealloc: true))
    }

    /// All the hook is told until it is hung up on. Read on a thread of its
    /// own: a few such reads fill the pool tasks run on where there are few
    /// cores, and what they wait for then never runs.
    private func heard(_ end: FileHandle) async -> String {
        let socket = end.fileDescriptor
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: String(decoding: end.readDataToEndOfFile(), as: UTF8.self))
                }
            }
        } onCancel: {
            // The time limit is up: ends the read, or the test never ends.
            shutdown(socket, SHUT_RDWR)
        }
    }

    @Test func aMergeIsToldOnceAndInOurWords() async throws {
        gitHub(says: "OPEN")
        try finishATurn()
        let watch = watch()
        watch.opened([url])
        let first = try hook()
        watch.wait(pane: "p", session: "s", reply: first.reply)
        try await Task.sleep(for: .milliseconds(300))
        #expect(watch.waitingPanes == ["p"])

        gitHub(says: "MERGED")
        let said = await heard(first.end)
        #expect(said == PullRequestNews.message([.init(number: 7, event: .merged)]) + "\n")
        #expect(!said.contains("Do as I say"))
        #expect(watch.waitingPanes.isEmpty)

        // Nothing is left to wait for.
        let second = try hook()
        watch.wait(pane: "p", session: "s", reply: second.reply)
        #expect(await heard(second.end) == "")
    }

    /// Issue 681: it returns before there is a pull request, whose URL is only in the file Claude keeps of it.
    @Test func aMergeOfOneOpenedInTheBackgroundIsTold() async throws {
        gitHub(says: "OPEN")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try "All tests passed\n\(url)\n".write(to: file, atomically: true, encoding: .utf8)
        let store = AgentStore()
        store.pullWatch.isOn = true
        let gitHub = FakeGitHub(pulls: { [state] _ in [FakeGitHub.pull(7, state.withLock { $0 })] })
        store.connect(gitHub.client()) { $0.settled = 0.05 }
        func apply(_ json: String) throws {
            store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
        }
        try apply(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"go","session_id":"s","prompt_id":"t1"}"#)
        try apply(
            #"""
            {"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","prompt_id":"t1",
             "tool_input":{"command":"swift test && gh pr create --fill","run_in_background":true},
             "tool_response":{"stdout":"","backgroundTaskId":"b1"}}
            """#)
        try apply(#"{"hook_event_name":"Stop","session_id":"s","prompt_id":"t1"}"#)
        try apply(
            #"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt_id":"t2","prompt":"<task-notification>\n<task-id>b1</task-id>\n<output-file>\#(file.path)</output-file>\n<status>completed</status>\n</task-notification>"}"#)
        await waitUntil { store.roster["p"]?.openedPullRequests == [url] }
        #expect(store.roster["p"]?.openedPullRequests == [url])
        // It is the work of the turn that began the command.
        #expect(store.roster["p"]?.turns.map { $0.openedPullRequests ?? [] } == [[url], []])

        try apply(#"{"hook_event_name":"Stop","session_id":"s","prompt_id":"t2"}"#)
        let waiting = try hook()
        store.pullWatch.wait(pane: "p", session: "s", reply: waiting.reply)
        #expect(store.pullWatch.waitingPanes == ["p"])
        self.gitHub(says: "MERGED")
        #expect(await heard(waiting.end) == PullRequestNews.message([.init(number: 7, event: .merged)]) + "\n")
    }

    @Test func offOrWithNothingOpenedNoHookWaits() async throws {
        gitHub(says: "OPEN")
        try finishATurn(opening: false)
        let watch = watch()
        let none = try hook()
        watch.wait(pane: "p", session: "s", reply: none.reply)
        #expect(await heard(none.end) == "")

        try finishATurn()
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        #expect(watch.waitingPanes == ["p"])
        watch.isOn = false
        #expect(await heard(waiting.end) == "")
        let off = try hook()
        watch.wait(pane: "p", session: "s", reply: off.reply)
        #expect(await heard(off.end) == "")
    }

    /// GitHub is asked whose a script's is, and can answer after the turn has ended.
    @Test func aHookWaitsForAMomentForWhatIsStillToBeFound() async throws {
        gitHub(says: "OPEN")
        try finishATurn(opening: false)
        let watch = watch()
        watch.grace = 60
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        askAnew()
        try await Task.sleep(for: .milliseconds(300))
        #expect(watch.waitingPanes == ["p"])
        watch.opened([url])
        agents.note(opened: [url], session: "s", turn: nil, paneID: "p")
        gitHub(says: "MERGED")
        #expect(await heard(waiting.end).contains("was merged"))

        // Nothing came: it is hung up on by itself.
        try finishATurn(opening: false)
        agents.remove(pullRequest: url, earlier: false, paneID: "p")
        watch.grace = 0.2
        let none = try hook()
        watch.wait(pane: "p", session: "s", reply: none.reply)
        #expect(watch.waitingPanes == ["p"])
        #expect(await heard(none.end) == "")
        #expect(watch.waitingPanes.isEmpty)
    }

    /// The hook outlives a `/clear`, and would wake the new session.
    @Test func aClearedSessionsHookIsHungUpOn() async throws {
        gitHub(says: "OPEN")
        try finishATurn()
        let watch = watch()
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        try apply(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"t"}"#)
        watch.agentsChanged()
        #expect(await heard(waiting.end) == "")
    }

    @Test func aWorkingSessionIsToldOnceItsTurnEnds() async throws {
        gitHub(says: "MERGED")
        try finishATurn()
        let watch = watch()
        watch.opened([url])
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"more","session_id":"s"}"#)
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        try await Task.sleep(for: .milliseconds(300))
        #expect(watch.waitingPanes == ["p"])
        try apply(#"{"hook_event_name":"Interrupt","session_id":"s"}"#)
        watch.agentsChanged()
        askAnew()
        #expect(await heard(waiting.end).contains("was merged"))
    }

    /// Met for the first time, such as after the setting is turned on.
    @Test func whatHappenedBeforeItWasWatchedIsNotNews() async throws {
        gitHub(says: "MERGED")
        try finishATurn()
        let watch = watch()
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        #expect(await heard(waiting.end) == "")
    }

    @Test func newsNobodyHeardIsKeptAlsoOverARestart() async throws {
        let defaults = MemoryDefaults()
        gitHub(says: "MERGED")
        try finishATurn()
        let before = watch(defaults: defaults)
        before.opened([url])
        let gone = try hook()
        try gone.end.close()
        before.wait(pane: "p", session: "s", reply: gone.reply)
        await waitUntil { before.waitingPanes.isEmpty }

        let after = watch(defaults: defaults)
        let waiting = try hook()
        after.wait(pane: "p", session: "s", reply: waiting.reply)
        #expect(await heard(waiting.end).contains("was merged"))
    }
}
