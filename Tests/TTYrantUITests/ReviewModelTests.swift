import AppKit
import Foundation
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct ReviewModelTests {
    private func wait(until done: () -> Bool) async throws {
        await waitUntil(done)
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

    /// A review of a turn that added files, two long ones if not told, in a
    /// repository of its own. Each has its text 30 lines before its end.
    private func reviewed(_ files: KeyValuePairs<String, Int> = ["a.txt": 150, "b.txt": 150], _ body: @MainActor (ReviewModel, _ root: String) async throws -> Void) async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-review-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["init", "--quiet"], in: repo.path) != nil)
        let before = try #require(GitSnapshot.take(in: repo.path))
        func lines(_ name: String, _ count: Int) -> String { (1...count).map { $0 == count - 30 ? "the Needle of \(name)" : "line \($0)" }.joined(separator: "\n") }
        for (name, count) in files {
            try lines(name, count).write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let after = try #require(GitSnapshot.take(in: repo.path))
        var turn = Agent.Turn(id: 1, prompt: "add files", sessionID: "s", started: Date(timeIntervalSince1970: 1))
        turn.ended = Date(timeIntervalSince1970: 2)
        turn.end = .finished
        turn.message = "Both files are there."
        var part = Agent.Turn.Part(root: repo.path, before: before)
        part.after = after
        part.files = files.map { GitSnapshot.File(path: $0.key, added: $0.value, deleted: 0) }
        turn.snapshots = [part]
        turn.touched = [repo.path]
        let model = ReviewModel(agentPane: "p", turn: turn, agentTitle: "repo", store: nil)
        try await wait { model.diffs.count == files.count }
        try await body(model, repo.path)
    }

    @Test func findGoesThroughTheTurnInTheOrderShown() async throws {
        try await reviewed { model, root in
            let (a, b) = (ReviewModel.key(root: root, path: "a.txt"), ReviewModel.key(root: root, path: "b.txt"))
            @MainActor func line(_ key: String) throws -> ReviewModel.Place {
                .line(key, try #require(model.diffs[key]?.lines.first { $0.text.contains("Needle") }).id)
            }
            model.startFinding()
            model.findText = "needle OF"
            #expect(model.matches == [try line(a), try line(b)])
            #expect(model.match == (try line(a)))
            // A folded file opens for its match, and the last leads to the first.
            model.toggleAllFolded()
            model.stepMatch(1)
            #expect(model.match == (try line(b)))
            #expect(model.folded == [a])
            model.stepMatch(1)
            #expect(model.match == (try line(a)))
            model.stepMatch(-1)
            #expect(model.match == (try line(b)))

            let first = try #require(model.diffs[a]?.lines.first { $0.kind == .added })
            model.startComment(root: root, path: "a.txt", on: first)
            model.draftText = "why not b.txt"
            model.saveDraft()
            let comment = try #require(model.comments.first)
            model.findText = "B.txt"
            #expect(model.matches == [.comment(a, comment.id), .path(b), try line(b)])
            model.findText = "files"
            #expect(model.matches == [.prompt, .message])
            model.findText = "nowhere"
            #expect(model.matches.isEmpty && model.match == nil)
            model.stepMatch(1)
            #expect(model.match == nil)
            model.findText = "NEEDLE of [ab]"
            model.findOptions.isRegex = true
            #expect(model.matches == [try line(a), try line(b)])
            #expect(model.match == (try line(a)))
            model.findOptions.isCaseSensitive = true
            #expect(model.matches.isEmpty)
            model.stopFinding()
            #expect(model.found == nil)
        }
    }

    /// The match is brought on screen and marked, in a file whose lines the
    /// view has not made yet.
    @Test func findScrollsToAMatchFarBelow() async throws {
        try await reviewed { model, _ in try await finds(["needle of b", "needle of a"], in: model) }
    }

    /// SwiftUI guesses the heights of files it has not made, and is far off
    /// where they differ this much.
    @Test func findScrollsPastFilesOfManyLengths() async throws {
        let files: KeyValuePairs = ["a.txt": 40, "b.txt": 900, "c.txt": 35, "d.txt": 500, "e.txt": 40, "f.txt": 700, "g.txt": 40, "h.txt": 300]
        try await reviewed(files) { model, _ in
            try await finds(["needle of h", "needle of a", "needle of g", "needle of c", "both files", "h.txt$", "needle of e", "add files"], in: model)
        }
    }

    /// Files folded away are passed over, and a comment is found under its line.
    @Test func findScrollsToCommentsAndPastFoldedFiles() async throws {
        let files: KeyValuePairs = ["a.txt": 300, "b.txt": 900, "c.txt": 40, "d.txt": 500]
        try await reviewed(files) { model, root in
            for (path, number, text) in [("b.txt", 455, "why is this"), ("d.txt", 321, "drop that")] {
                let line = try #require(model.diffs[ReviewModel.key(root: root, path: path)]?.lines.first { $0.new == number })
                model.startComment(root: root, path: path, on: line)
                model.draftText = text
                model.saveDraft()
            }
            model.toggleAllFolded()
            try await finds(["drop that", "needle of a", "why is this", "c.txt$", "drop that", "add files", "both files"], in: model)
        }
    }

    /// The views in a view, by class.
    private func classes(in view: NSView) -> [String: Int] {
        view.subviews.reduce(into: [String(describing: type(of: view)): 1]) { $0.merge(classes(in: $1), uniquingKeysWith: +) }
    }

    /// Looks for each text in turn, until its mark is on screen.
    private func finds(_ texts: [String], in model: ReviewModel) async throws {
        let pane = ReviewPane(model: model, appearance: Appearance())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.orderFront(nil)
        defer { window.close() }
        // The mark of the match Find is at. In Claude's message it is yellow.
        @MainActor func marks() throws -> Int {
            let green = model.match == .message ? 0.9...1 : 0.5...0.75
            pane.view.layoutSubtreeIfNeeded()
            let image = try #require(pane.view.bitmapImageRepForCachingDisplay(in: pane.view.bounds))
            pane.view.cacheDisplay(in: pane.view.bounds, to: image)
            if let path = ProcessInfo.processInfo.environment["FIND_PNG"] {
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            var count = 0
            for x in stride(from: 0, to: image.pixelsWide, by: 6) {
                for y in stride(from: 0, to: image.pixelsHigh, by: 6) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                        color.redComponent > 0.9, green.contains(color.greenComponent), color.blueComponent < 0.5 { count += 1 }
                }
            }
            return count
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try marks() == 0)
        #expect(pane.performFind(.showFindInterface))
        model.findOptions.isRegex = true
        for text in texts {
            model.findText = text
            var seen = 0
            try await Task.sleep(for: .milliseconds(100))
            try await waitUntil(every: .milliseconds(100)) {
                seen = try marks()
                return seen > 0
            }
            #expect(seen > 0, "\(text)")
            // Each is a view of its own, and takes tens of KB. All the lines would have thousands.
            let fields = classes(in: pane.view)["SelectionTextField"] ?? 0
            #expect((1...600).contains(fields), "\(text): \(fields) lines made")
        }
    }

    /// Closed, the turn's session can be resumed; the pane that does takes the
    /// turn over, whatever Claude ran in the old pane since.
    @Test func aClosedSessionIsResumedAndItsPaneTakesTheTurnOver() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let turn = Agent.Turn(id: 1, prompt: "mine", sessionID: "s", started: Date(timeIntervalSince1970: 1))
        try TurnArchive(sessionID: "s", transcriptPath: nil, turns: [turn]).save(in: dir)
        let store = AgentStore(archive: dir)
        func apply(_ pane: String, _ name: String, _ session: String, prompt: String? = nil) {
            var event = AgentEvent(paneID: pane, name: name)
            event.sessionID = session
            event.prompt = prompt
            event.reason = name == "SessionStart" ? "resume" : nil
            store.apply(event)
        }
        let model = ReviewModel(agentPane: "p", turn: turn, agentTitle: "repo", store: store)
        // Another Claude in the old pane has a turn of the same number.
        apply("p", "SessionStart", "other")
        apply("p", "UserPromptSubmit", "other", prompt: "not mine")
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.turn.prompt == "mine")

        #expect(model.canResume)
        var asked: [String] = []
        model.resume = { asked.append($0); return true }
        model.resumeSession()
        model.resumeSession()
        try await wait { !asked.isEmpty }
        #expect(asked == ["s"] && model.isResuming)

        apply("q", "SessionStart", "s")
        try await wait { model.agentPane == "q" && !model.isResuming }
        #expect(model.agentPane == "q" && !model.canResume && !model.isResuming)
        model.toggleReviewed()
        #expect(store.roster["q"]?.turns.first?.reviewed == true)

        apply("q", "SessionEnd", "s")
        #expect(model.canResume)
    }
}
