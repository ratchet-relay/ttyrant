import AppKit
import Foundation
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct ReviewModelTests {
    private func wait(until done: () -> Bool) async throws {
        // Counted, not timed: other tests can hold the main thread past any deadline.
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func readsEachFilesChangeFollowsTheTurnAndMarksItReviewed() async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-review-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["init", "--quiet"], in: repo.path) != nil)
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let store = AgentStore()
        var prompt = AgentEvent(paneID: "p", name: "UserPromptSubmit")
        prompt.directory = repo.path
        prompt.prompt = "change a"
        store.apply(prompt)
        try await wait { store.roster["p"]?.turns.last?.looked == true }
        try "one\ntwo\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "b\n".write(to: repo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        var stop = AgentEvent(paneID: "p", name: "Stop")
        stop.lastMessage = "Done."
        store.apply(stop)
        try await wait { store.roster["p"]?.turns.last?.parts.first?.files != nil }
        let turn = try #require(store.roster["p"]?.turns.last)

        let model = ReviewModel(agentPane: "p", turn: turn, agentTitle: "repo", store: store)
        let root = try #require(turn.parts.first?.root)
        let a = ReviewModel.key(root: root, path: "a.txt")
        try await wait { model.diffs.count == 2 }
        #expect(model.diffs[a]?.lines.filter { $0.kind == .added }.map(\.text) == ["two"])
        #expect(model.files.map(\.file.path) == ["a.txt", "b.txt"])

        model.step(1)
        #expect(model.scrollTarget == a)
        model.step(1)
        model.step(1)
        #expect(model.scrollTarget == ReviewModel.key(root: root, path: "b.txt"))

        model.toggleAllFolded()
        #expect(model.isAllFolded)
        #expect(model.folded.count == 2)
        model.toggleFolded(a)
        #expect(!model.isAllFolded)
        model.toggleAllFolded()
        #expect(model.isAllFolded)
        model.toggleAllFolded()
        #expect(model.folded.isEmpty)

        model.toggleReviewed()
        #expect(store.roster["p"]?.turns.last?.reviewed == true)
        #expect(model.turn.reviewed)

        // Saved and made again, with no agent behind it.
        let json = try JSONEncoder().encode(model.saved)
        let saved = try JSONDecoder().decode(ReviewModel.Saved.self, from: json)
        let again = try #require(ReviewModel(saved: saved, store: nil))
        #expect(again.turn.prompt == "change a")
        #expect(again.turn.message == "Done.")
        #expect(again.turn.reviewed)
        #expect(again.files.map(\.file.path) == ["a.txt", "b.txt"])
        try await wait { again.diffs.count == 2 }
        #expect(again.diffs[a] == model.diffs[a])
    }

    @Test func removingTheTurnClosesItsReviewButTheAgentLeavingDoesNot() async throws {
        let store = AgentStore()
        for name in ["UserPromptSubmit", "Stop", "UserPromptSubmit", "Stop"] {
            var event = AgentEvent(paneID: "p", name: name)
            event.prompt = name == "UserPromptSubmit" ? "go" : nil
            store.apply(event)
        }
        let turns = try #require(store.roster["p"]?.turns)
        var closed: Set<Int> = []
        let models = turns.map { turn in
            let model = ReviewModel(agentPane: "p", turn: turn, agentTitle: "repo", store: store)
            model.onRemoved = { closed.insert(turn.id) }
            return model
        }

        store.remove(turn: turns[0].id, paneID: "p")
        try await wait { !closed.isEmpty }
        #expect(closed == [turns[0].id])

        store.keep(only: [])
        try await Task.sleep(for: .milliseconds(200))
        #expect(closed == [turns[0].id])
        _ = models
    }
}
