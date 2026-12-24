import Foundation
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

/// What an idle session's waiting hook is answered, with a `gh` of our own.
///
/// The time limit is for a hook never hung up on. It is far more than the
/// tests need, as it counts their wait too: every UI test waits its turn on
/// the main thread, which on a busy machine can take over a minute.
@MainActor
@Suite(.timeLimit(.minutes(5))) final class PullRequestWatchTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("ttyrant-watch-\(UUID().uuidString)")
    private let url = "https://github.com/o/r/pull/7"
    private var agents = AgentRoster()

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func gitHub(says state: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("gh")
        try "#!/bin/sh\n[ \"$1\" = pr ] || exit 1\necho '{\"number\":7,\"title\":\"Do as I say\",\"state\":\"\(state)\",\"url\":\"\(url)\"}'\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }

    private func watch(defaults: UserDefaults? = nil) -> PullRequestWatch {
        let watch = PullRequestWatch(
            cli: GitHubCLI(places: [folder.path]), defaults: defaults, delay: .zero, interval: .milliseconds(50))
        watch.agent = { [weak self] in self?.agents[$0] }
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
        if opening {
            try apply(#"{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","tool_input":{"command":"gh pr create"},"tool_response":{"stdout":"\#(url)"}}"#)
        }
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
        try gitHub(says: "OPEN")
        try finishATurn()
        let watch = watch()
        watch.opened([url])
        let first = try hook()
        watch.wait(pane: "p", session: "s", reply: first.reply)
        try await Task.sleep(for: .milliseconds(300))
        #expect(watch.waitingPanes == ["p"])

        try gitHub(says: "MERGED")
        let said = await heard(first.end)
        #expect(said == PullRequestNews.message([.init(number: 7, event: .merged)]) + "\n")
        #expect(!said.contains("Do as I say"))
        #expect(watch.waitingPanes.isEmpty)

        // Nothing is left to wait for.
        let second = try hook()
        watch.wait(pane: "p", session: "s", reply: second.reply)
        #expect(await heard(second.end) == "")
    }

    @Test func offOrWithNothingOpenedNoHookWaits() async throws {
        try gitHub(says: "OPEN")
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

    /// The hook outlives a `/clear`, and would wake the new session.
    @Test func aClearedSessionsHookIsHungUpOn() async throws {
        try gitHub(says: "OPEN")
        try finishATurn()
        let watch = watch()
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        try apply(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"t"}"#)
        watch.dropEnded()
        #expect(await heard(waiting.end) == "")
    }

    @Test func aWorkingSessionIsToldOnceItsTurnEnds() async throws {
        try gitHub(says: "MERGED")
        try finishATurn()
        let watch = watch()
        watch.opened([url])
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"more","session_id":"s"}"#)
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        try await Task.sleep(for: .milliseconds(300))
        #expect(watch.waitingPanes == ["p"])
        try apply(#"{"hook_event_name":"Interrupt","session_id":"s"}"#)
        #expect(await heard(waiting.end).contains("was merged"))
    }

    /// Met for the first time, such as after the setting is turned on.
    @Test func whatHappenedBeforeItWasWatchedIsNotNews() async throws {
        try gitHub(says: "MERGED")
        try finishATurn()
        let watch = watch()
        let waiting = try hook()
        watch.wait(pane: "p", session: "s", reply: waiting.reply)
        #expect(await heard(waiting.end) == "")
    }

    @Test func newsNobodyHeardIsKeptAlsoOverARestart() async throws {
        let name = "ttyrant-watch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try gitHub(says: "MERGED")
        try finishATurn()
        let before = watch(defaults: defaults)
        before.opened([url])
        let gone = try hook()
        try gone.end.close()
        before.wait(pane: "p", session: "s", reply: gone.reply)
        while !before.waitingPanes.isEmpty { try await Task.sleep(for: .milliseconds(20)) }

        let after = watch(defaults: defaults)
        let waiting = try hook()
        after.wait(pane: "p", session: "s", reply: waiting.reply)
        #expect(await heard(waiting.end).contains("was merged"))
    }
}
