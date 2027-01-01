import AppKit
import Foundation
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

// One at a time: each draws a review, and all the UI tests share the main thread.
@MainActor @Suite(.serialized) struct ReviewModelTests {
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

        store.knowsPanes = true
        try await Task.sleep(for: .milliseconds(200))
        #expect(closed == [turns[0].id])
        _ = models
    }

    /// A review of a turn that added files, two long ones if not told, in a
    /// repository of its own. Each has its text 30 lines before its end.
    private func reviewed(_ files: KeyValuePairs<String, Int> = ["a.txt": 150, "b.txt": 150], line: ((Int) -> String)? = nil, before old: ((Int) -> String)? = nil, _ body: @MainActor (ReviewModel, _ root: String) async throws -> Void) async throws {
        try await reviewed(files.map { $0 }, line: line, before: old, body)
    }

    private func reviewed(_ files: [(key: String, value: Int)], line: ((Int) -> String)?, before old: ((Int) -> String)?, _ body: @MainActor (ReviewModel, _ root: String) async throws -> Void) async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-review-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["init", "--quiet"], in: repo.path) != nil)
        if let old {
            for (name, count) in files {
                try (1...count).map(old).joined(separator: "\n").write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        }
        let before = try #require(GitSnapshot.take(in: repo.path))
        func lines(_ name: String, _ count: Int) -> String { (1...count).map { $0 == count - 30 ? "the Needle of \(name)" : line?($0) ?? "line \($0)" }.joined(separator: "\n") }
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

    /// Shows a review in a window, for as long as `body` runs.
    private func shown(_ model: ReviewModel, _ body: @MainActor (NSWindow, NSScrollView) async throws -> Void) async throws {
        let pane = ReviewPane(model: model, appearance: Appearance())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.orderFront(nil)
        defer { window.close() }
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        try await wait { find(pane.view).map { ($0.documentView?.frame.height ?? 0) > 1000 } == true }
        try await body(window, try #require(find(pane.view)))
    }

    /// Waits until the view has neither scrolled nor changed its height for a while.
    private func settled(_ scroll: NSScrollView) async throws {
        var still = 0
        var last = (CGFloat.nan, CGFloat.nan)
        for _ in 0..<400 where still < 5 {
            try await Task.sleep(for: .milliseconds(30))
            let now = (scroll.contentView.bounds.minY, scroll.documentView?.frame.height ?? 0)
            still = now == last ? still + 1 : 0
            last = now
        }
    }

    /// Waits until something is true and stays so for a few looks. The view is
    /// late when others hold the main thread, so that it stands still says nothing.
    private func holds(_ isTrue: () -> Bool) async -> Bool {
        var looks = 0
        await waitUntil(every: .milliseconds(30)) {
            looks = isTrue() ? looks + 1 : 0
            return looks == 5
        }
        return isTrue()
    }

    /// How wide the review is in a pane: a wide one lists the keys beside it.
    private static func room(in width: CGFloat) -> CGFloat {
        width >= 760 ? width - ReviewKeys.width(font: Appearance().appFont) : width
    }

    /// Whether the review has the start of a file at the top, or as near to it as it can.
    private func isAt(_ key: String, _ model: ReviewModel, _ scroll: NSScrollView) -> Bool {
        guard let top = model.view.tops[key] else { return false }
        let y = scroll.contentView.bounds.minY
        return abs(y - max(min(top, model.view.whole - model.view.height), 0)) < 1 && abs(y - model.view.offset) < 1
    }

    /// Where the line the keys are at is from the top. Nil when it is not made.
    private func cursorTop(_ model: ReviewModel) -> CGFloat? {
        model.cursorFrame.flatMap { $0.place == model.cursor ? $0.rect.minY : nil }
    }

    private func showsCursor(_ model: ReviewModel) -> Bool { cursorTop(model).map { (36...440).contains($0) } == true }

    /// Scrolls as the wheel does: SwiftUI can undo a scroll it is not told of.
    /// A wheel turns on until it is there, as one event can be lost on a busy machine.
    private func wheel(_ scroll: NSScrollView, of model: ReviewModel, to y: CGFloat) async throws {
        func isThere() -> Bool { abs(scroll.contentView.bounds.minY - y) < 2 }
        for _ in 0..<20 where !isThere() {
            let way = Int32((scroll.contentView.bounds.minY - y).rounded())
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: way, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            for _ in 0..<20 where !isThere() { try await Task.sleep(for: .milliseconds(20)) }
        }
        try #require(await holds { abs(scroll.contentView.bounds.minY - y) < 2 && abs(model.view.offset - y) < 2 })
    }

    /// Lines that wrap, with tabs, other alphabets and a note among them.
    private static func mixed(_ number: Int) -> String {
        let word = ["alpha", "beta(gamma:", "a_much_longer_identifier", "/usr/local/share/x.swift", "->", "\"text\"", "x-y-z"]
        let words = (0..<(number * 7 % 45)).map { word[($0 * 3 + number) % word.count] }.joined(separator: " ")
        return switch number % 9 {
        case 0: "\t\t" + words + "\tend"
        case 1: "caf\u{E9} \u{2192} " + words
        case 2: "\u{65E5}\u{672C}\u{8A9E} \u{1F600} " + words
        default: "    " + words
        }
    }

    /// `j` and `k` put each file's name at the top, however far off, and the
    /// review is as tall wherever it is scrolled to.
    @Test func stepsLandOnTheirFileAndTheHeightStays() async throws {
        let files: KeyValuePairs = ["a.txt": 40, "b.txt": 200, "c.txt": 35, "d.txt": 130, "e.txt": 40, "f.txt": 100]
        try await reviewed(files, line: Self.mixed) { model, root in
            let line = try #require(model.diffs[ReviewModel.key(root: root, path: "d.txt")]?.lines.first { $0.new == 65 })
            model.startComment(root: root, path: "d.txt", on: line)
            model.draftText = String(repeating: "a comment that wraps ", count: 20)
            model.saveDraft()
            try await shown(model) { window, scroll in
                @MainActor func height() -> CGFloat { scroll.documentView?.frame.height ?? 0 }
                @MainActor func settle() async throws { try await settled(scroll) }
                try await settle()
                for width in [800.0, 560] {
                    window.setContentSize(NSSize(width: width, height: 500))
                    try await settle()
                    // The files are where the new width has them.
                    try #require(await holds { abs(height() - model.view.whole) < 1 && abs(scroll.frame.width - Self.room(in: width)) < 1 })
                    let whole = height()
                    // Where each file starts, from the heights alone. A scroll bar that always shows takes some of the width.
                    let heights = DiffHeights()
                    var tops: [CGFloat] = []
                    var top: CGFloat = 0
                    for (path, _) in files {
                        tops.append(top)
                        let key = ReviewModel.key(root: root, path: path)
                        top += heights.lines(of: try #require(model.diffs[key]), key: key, width: scroll.contentView.bounds.width - 40, font: model.codeFont).height
                    }
                    let keys = files.map { ReviewModel.key(root: root, path: $0.key) }
                    model.show(keys[0])
                    try #require(await holds { isAt(keys[0], model, scroll) })
                    let first = scroll.contentView.bounds.minY
                    var places = [first]
                    for index in 1..<files.count {
                        model.step(1)
                        try #require(await holds { isAt(keys[index], model, scroll) }, "\(width) \(index)")
                        places.append(scroll.contentView.bounds.minY)
                        #expect(abs(height() - whole) < 1)
                    }
                    // Between two names: the first one, its lines' border and the gaps, the same for each file.
                    let chrome = places[1] - places[0] - tops[1]
                    #expect((40...80).contains(chrome))
                    for index in 1..<files.count {
                        let comment = index > 3 ? places[4] - places[3] - (tops[4] - tops[3]) - chrome : 0
                        #expect(abs(places[index] - first - tops[index] - chrome * CGFloat(index) - comment) < 1, "\(width) \(index)")
                    }
                    for (index, place) in places.enumerated().reversed() {
                        model.show(keys[index])
                        try #require(await holds { abs(scroll.contentView.bounds.minY - place) < 1 }, "back to \(index)")
                    }
                    // From end to end, as by the scroll bar, with every line made on the way.
                    for y in stride(from: 0, to: whole, by: 1500) {
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        try await Task.sleep(for: .milliseconds(10))
                        #expect(abs(height() - whole) < 1, "at \(y)")
                    }
                }
            }
        }
    }

    /// Counts how often a review moves: a scroll that arrives in steps, or goes
    /// by and comes back, moves it more than once.
    @MainActor private final class Moves: NSObject {
        private(set) var count = 0
        private var last: CGFloat

        init(_ scroll: NSScrollView) {
            last = scroll.contentView.bounds.minY
            super.init()
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }

        @objc private func moved(_ note: Notification) {
            guard let y = (note.object as? NSView)?.bounds.minY, y != last else { return }
            last = y
            count += 1
        }
    }

    /// In a long review with a file shown whole, each file, line and match is
    /// gone to in one scroll, however far off it is.
    @Test func aLongReviewGoesToEachPlaceInOneScroll() async throws {
        let files = (0..<40).map { (key: String(format: "f%02d.txt", $0), value: $0 == 20 ? 3000 : 60 + $0 * 53 % 300) }
        try await reviewed(files, line: { $0 % 40 < 25 ? Self.mixed($0) : "row \($0)" }, before: { "row \($0)" }) { model, root in
            let keys = files.map { ReviewModel.key(root: root, path: $0.key) }
            try await shown(model) { window, scroll in
                @MainActor func press(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) async throws {
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                    if modifiers.contains(.command) { #expect(window.performKeyEquivalent(with: event)) } else { window.sendEvent(event) }
                }
                let moves = Moves(scroll)
                // Does something, and waits until the review is where that has it.
                @MainActor func goes(_ what: String, _ act: () async throws -> Void, to isThere: () -> Bool) async throws {
                    let (count, from) = (moves.count, scroll.contentView.bounds.minY)
                    try await act()
                    let isHeld = await holds(isThere)
                    try #require(isHeld, "\(what)")
                    try await settled(scroll)
                    let moved = moves.count - count
                    #expect(moved == (scroll.contentView.bounds.minY == from ? 0 : 1), "\(what): \(moved) scrolls")
                }
                @MainActor func showsMatch() -> Bool {
                    guard let match = model.match, let frame = model.spots[match] else { return false }
                    return frame.minY - model.view.offset >= 40 && frame.maxY - model.view.offset <= model.view.height
                }
                window.makeKey()
                try await settled(scroll)
                #expect((scroll.documentView?.frame.height ?? 0) > 60_000)

                for index in [39, 0, 21, 22, 38, 1, 20] {
                    try await goes("file \(index)") { model.show(keys[index]) } to: { isAt(keys[index], model, scroll) }
                }
                // Among the lines of the long file, which is then shown whole around the one the keys are at.
                try await press("\r", 36)
                try await goes("line") { for _ in 0..<60 { model.step(1) } } to: { showsCursor(model) }
                let y = try #require(cursorTop(model))
                try await goes("whole file") {
                    try await press("\\", 42, .command)
                    try await wait { model.diffs[keys[20]]?.lines.count ?? 0 >= 3000 }
                } to: { cursorTop(model).map { abs($0 - y) < 2 } == true }
                try await wheel(scroll, of: model, to: 300)
                try await goes("line left far below") { model.step(1) } to: { showsCursor(model) }

                model.startFinding()
                try await settled(scroll)
                for name in ["f39", "f00", "f20", "f21", "f02"] {
                    try await goes("match in \(name)") { model.findText = "needle of \(name)" } to: { showsMatch() }
                }
                model.stopFinding()
                try await settled(scroll)

                // A file gone to stays at the top at each width.
                try await goes("file 30") { model.show(keys[30]) } to: { isAt(keys[30], model, scroll) }
                for width in [600.0, 800] {
                    window.setContentSize(NSSize(width: width, height: 500))
                    let isHeld = await holds { abs(scroll.frame.width - Self.room(in: width)) < 1 && isAt(keys[30], model, scroll) }
                    #expect(isHeld, "\(width)")
                }
            }
        }
    }

    /// Every view of code lines in the review.
    private func codeViews(in view: NSView?) -> [DiffLinesView] {
        guard let view else { return [] }
        return (view as? DiffLinesView).map { [$0] } ?? view.subviews.flatMap(codeViews)
    }

    /// The lines made and with no comments above them in their file, by file and
    /// index, with how far each is from the top. Some are off the screen. Worked
    /// out from where the files are, not from the views.
    private func lines(of model: ReviewModel, in scroll: NSScrollView, _ heights: DiffHeights) -> [ReviewModel.Place: CGFloat] {
        var found: [ReviewModel.Place: CGFloat] = [:]
        for view in codeViews(in: scroll.documentView) {
            guard let top = model.view.tops[view.key], let diff = model.diffs[view.key] else { continue }
            let measured = heights.lines(of: diff, key: view.key, width: scroll.contentView.bounds.width - 40, font: model.codeFont)
            // Its name, a gap and the border come first.
            for index in view.rows.keys { found[.line(view.key, index)] = top - model.view.offset + 46 + measured.height(0..<index) }
        }
        return found
    }

    /// A drag selects code across lines, without numbers and signs, Copy takes
    /// it, and the keys stay the review's.
    @Test func codeIsSelectedAcrossLinesAndTheKeysStay() async throws {
        try await reviewed(["a.txt": 200, "b.txt": 200], line: { "row \($0)" }) { model, root in
            let a = ReviewModel.key(root: root, path: "a.txt")
            try await shown(model) { window, scroll in
                try await settled(scroll)
                let view = try #require(codeViews(in: scroll.documentView).first { $0.key == a })
                let content = try #require(view.content)
                let indent = DiffLineRow.leading + content.numberWidth * 2 + DiffLineRow.signWidth
                let digit = ("0" as NSString).size(withAttributes: [.font: content.font]).width
                @MainActor func send(_ type: NSEvent.EventType, line: Int, characters: CGFloat, clicks: Int = 1) throws {
                    let point = NSPoint(x: indent + characters * digit + 1, y: content.top(line) + content.height(line) / 2)
                    let event = try #require(NSEvent.mouseEvent(
                        with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
                    // To the view under it: a window that is not key keeps the first click.
                    let hit = try #require(window.contentView?.superview?.hitTest(event.locationInWindow))
                    #expect(hit === view)
                    if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseDragged(with: event) }
                }
                window.makeKey()
                // What git says of the file and the hunk come first.
                #expect(content.lines[2].text == "row 1")
                try send(.leftMouseDown, line: 2, characters: 4)
                try send(.leftMouseDragged, line: 4, characters: 3)
                #expect(view.selectedText == "1\nrow 2\nrow")
                // Whether Copy finds one to do it, from what has the keys up.
                @MainActor func canCopy() -> Bool {
                    sequence(first: window.firstResponder, next: { $0?.nextResponder }).prefix { $0 != nil }.contains { $0?.responds(to: #selector(NSText.copy(_:))) == true }
                }
                #expect(canCopy())
                try send(.leftMouseDown, line: 3, characters: 1, clicks: 2)
                #expect(view.selectedText == "row")
                // On the right half of its last letter too.
                try send(.leftMouseDown, line: 3, characters: 2.7, clicks: 2)
                #expect(view.selectedText == "row")
                // Dragged on, it stays whole, and grows by words either way.
                try send(.leftMouseDragged, line: 3, characters: 1)
                #expect(view.selectedText == "row")
                try send(.leftMouseDragged, line: 4, characters: 1)
                #expect(view.selectedText == "row 2\nrow")
                try send(.leftMouseDragged, line: 2, characters: 4.2)
                #expect(view.selectedText == "1\nrow")
                // Three clicks go by lines.
                try send(.leftMouseDown, line: 3, characters: 1, clicks: 3)
                try send(.leftMouseDragged, line: 3, characters: 2)
                #expect(view.selectedText == "row 2")
                try send(.leftMouseDragged, line: 2, characters: 2)
                #expect(view.selectedText == "row 1\nrow 2")
                try send(.leftMouseDown, line: 3, characters: 1, clicks: 2)

                for (key, code) in [("j", UInt16(38)), ("\r", 36)] {
                    let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
                    window.sendEvent(try #require(event))
                    try await settled(scroll)
                }
                #expect(model.cursor?.file == a)

                // A click with nothing dragged selects nothing, and leaves nothing to copy.
                try send(.leftMouseDown, line: 5, characters: 2)
                #expect(view.selectedText == nil && !canCopy())

                // The line under the pointer has a button to comment on it.
                let over = NSPoint(x: indent, y: content.top(4) + 3)
                let moved = try #require(NSEvent.mouseEvent(
                    with: .mouseMoved, location: view.convert(over, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 0, pressure: 0))
                view.mouseMoved(with: moved)
                let button = try #require(view.subviews.compactMap { $0 as? NSButton }.first { !$0.isHidden })
                #expect(content.top(4) <= button.frame.midY && button.frame.midY < content.top(5))
                #expect(view.cursor(at: NSPoint(x: button.frame.midX, y: button.frame.midY)) == .pointingHand)
                #expect(view.cursor(at: over) == .iBeam)
                // Not `performClick`: it waits for events, which ends the run loop the tests are on.
                #expect(button.sendAction(button.action, to: button.target))
                #expect(model.draft?.line.id == 4 && button.isHidden)
                // Not again while it is written: that would throw away what is typed.
                model.draftText = "typed"
                try await settled(scroll)
                view.mouseMoved(with: moved)
                #expect(view.subviews.allSatisfy { !($0 is NSButton) || $0.isHidden })
                #expect(view.rows[4]?.accessibilityCustomActions() == nil && view.rows[3]?.accessibilityCustomActions()?.count == 1)
                #expect(model.draftText == "typed")
            }
        }
    }

    /// What moves up onto the screen as a file above it is folded has its lines at once.
    @Test func foldingAFileShowsTheLinesOfTheNext() async throws {
        try await reviewed(["a.txt": 900, "b.txt": 200]) { model, root in
            let (a, b) = (ReviewModel.key(root: root, path: "a.txt"), ReviewModel.key(root: root, path: "b.txt"))
            try await shown(model) { _, scroll in
                try await settled(scroll)
                @MainActor func rows() -> Int { codeViews(in: scroll.documentView).first { $0.key == b }?.rows.count ?? 0 }
                #expect(rows() == 0)
                model.toggleFolded(a)
                #expect(await holds { rows() > 15 }, "\(rows())")
                model.toggleFolded(a)
                #expect(await holds { rows() == 0 }, "\(rows())")
            }
        }
    }

    /// A box opened above the match Find is at, or closed, parts the lines
    /// anew, and the match is still gone to.
    @Test func findGoesToItsMatchAfterABoxOpensAboveIt() async throws {
        try await reviewed(["a.txt": 150, "b.txt": 150]) { model, root in
            let a = ReviewModel.key(root: root, path: "a.txt")
            try await shown(model) { _, scroll in
                try await settled(scroll)
                @MainActor func shows() -> Bool {
                    guard let match = model.match, let frame = model.spots[match] else { return false }
                    return frame.minY - model.view.offset >= 40 && frame.maxY - model.view.offset <= model.view.height
                }
                model.startFinding()
                model.findText = "needle of a"
                #expect(model.matches.count == 1)
                #expect(await holds(shows))
                let line = try #require(model.diffs[a]?.lines.first { $0.new == 50 })
                for isOpening in [true, false] {
                    if isOpening { model.startComment(root: root, path: "a.txt", on: line) } else { model.cancelDraft() }
                    try await settled(scroll)
                    try await wheel(scroll, of: model, to: 0)
                    model.stepMatch(1)
                    #expect(await holds(shows), "opening: \(isOpening)")
                }
            }
        }
    }

    /// Scrolled through, a file's lines go on using the same few views, each on
    /// its line, and the name pinned over them still takes the clicks.
    @Test func scrollingUsesTheSameRowsAgain() async throws {
        try await reviewed(["a.txt": 600]) { model, _ in
            try await shown(model) { window, scroll in
                try await settled(scroll)
                let view = try #require(codeViews(in: scroll.documentView).first)
                try await wheel(scroll, of: model, to: 1500)
                let before = Set(view.subviews.map(ObjectIdentifier.init))
                for y in stride(from: CGFloat(1560), through: 3000, by: 240) { try await wheel(scroll, of: model, to: y) }
                #expect(Set(view.subviews.map(ObjectIdentifier.init)).subtracting(before).count <= 3)
                let content = try #require(view.content)
                for (index, row) in view.rows {
                    #expect(row.frame.minY == content.top(index) && row.frame.height == content.height(index) && !row.isHidden)
                    #expect(row.accessibilityValue() as? String == content.lines[index].text)
                }
                let screen = view.convert(scroll.contentView.bounds, from: scroll.contentView)
                for y in stride(from: screen.minY, to: screen.maxY, by: 10) { #expect(view.rows[content.index(at: y)] != nil) }

                // The name at the top takes the clicks, though lines are under it.
                let root = try #require(window.contentView?.superview)
                @MainActor func hit(_ y: CGFloat) -> NSView? { root.hitTest(scroll.convert(NSPoint(x: 200, y: y), to: nil)) }
                #expect(hit(100) === view && hit(15) != nil && hit(15) !== view)
            }
        }
    }

    /// They go by the file on screen, not by the one last gone to.
    @Test func stepsGoFromTheFileOnScreen() async throws {
        let files: KeyValuePairs = ["a.txt": 200, "b.txt": 200, "c.txt": 200, "d.txt": 3, "e.txt": 3]
        try await reviewed(files) { model, root in
            let keys = files.map { ReviewModel.key(root: root, path: $0.key) }
            try await shown(model) { _, scroll in
                @MainActor func scrolled(to y: CGFloat) async throws { try await wheel(scroll, of: model, to: y) }
                @MainActor func stepped(_ offset: Int, to file: Int?) async throws -> CGFloat {
                    model.step(offset)
                    if let file { try #require(await holds { isAt(keys[file], model, scroll) }, "file \(file)") } else { try await settled(scroll) }
                    // Long enough that it no longer counts as on its way.
                    try await Task.sleep(for: .milliseconds(450))
                    return scroll.contentView.bounds.minY
                }
                try await settled(scroll)
                let tops = try keys.map { try #require(model.view.tops[$0]) }
                let end = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height

                // At the very top there is none before.
                var y = try await stepped(-1, to: nil)
                #expect(y == 0 && model.current == nil && model.marked == nil)
                #expect(!model.toggleMarkedSelected())
                y = try await stepped(1, to: 0)
                #expect(abs(y - tops[0]) < 1)
                // Within the third file: back to its start, then to the second.
                try await scrolled(to: tops[2] + 900)
                #expect(model.marked == keys[2])
                // The mark is what is picked to revert.
                try await wait { model.revertStates[keys[2]] == .ready }
                #expect(model.toggleMarkedSelected() && model.selected == [keys[2]])
                if let path = ProcessInfo.processInfo.environment["FIND_PNG"] {
                    let view = try #require(scroll.window?.contentView)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                #expect(model.toggleMarkedSelected() && model.selected.isEmpty)
                y = try await stepped(-1, to: 2)
                #expect(abs(y - tops[2]) < 1)
                y = try await stepped(-1, to: 1)
                #expect(abs(y - tops[1]) < 1)
                try await scrolled(to: tops[0] + 900)
                y = try await stepped(1, to: 1)
                #expect(abs(y - tops[1]) < 1)
                // The last ones cannot come to the top, and are gone through all the same.
                try await scrolled(to: tops[2] + 10)
                for index in [3, 4, 4] {
                    y = try await stepped(1, to: index)
                    #expect(abs(y - end) < 1 && model.current == index && model.marked == keys[index])
                }
                _ = try await stepped(-1, to: 3)
                #expect(model.current == 3)
                // Faster than the scroll, each press still counts.
                model.show(keys[0])
                model.step(1)
                model.step(1)
                try #require(await holds { abs(scroll.contentView.bounds.minY - tops[2]) < 1 })
            }
        }
    }

    /// By the keys themselves: into a file's lines, along them with the screen
    /// following, a comment on one, and back out.
    @Test func keysMoveAlongLinesAndCommentOnOne() async throws {
        try await reviewed(["a.txt": 200, "b.txt": 200], line: { "row \($0)" }) { model, root in
            let (a, b) = (ReviewModel.key(root: root, path: "a.txt"), ReviewModel.key(root: root, path: "b.txt"))
            try await shown(model) { window, scroll in
                @MainActor func press(_ key: String, _ code: UInt16 = 0) async throws {
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        let event = NSEvent.keyEvent(
                            with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
                        window.sendEvent(try #require(event))
                    }
                    try await settled(scroll)
                }
                @MainActor func number() -> Int? {
                    guard case .line(let key, let id)? = model.cursor else { return nil }
                    return model.diffs[key]?.lines[id].new
                }
                window.makeKey()
                try await settled(scroll)
                try await press("j")
                #expect(model.marked == a)
                try await press("\r", 36)
                #expect(number() == 1)
                for _ in 0..<40 { model.step(1) }
                try await press("j")
                #expect(number() == 42 && model.marked == a)
                try #require(await holds { showsCursor(model) })
                for _ in 0..<30 { model.step(-1) }
                try await press("k")
                #expect(number() == 11)
                try #require(await holds { showsCursor(model) })

                try await press("c", 8)
                #expect(model.draft?.line.new == 11 && model.draft?.path == "a.txt")
                model.draftText = "why"
                model.saveDraft()
                try await settled(scroll)
                #expect(model.comments.map(\.line) == [11])
                // The keys are the review's again, from the same line.
                try await press("j")
                #expect(number() == 12)
                // Once it is there: until then the review goes on bringing it into view.
                try #require(await holds { showsCursor(model) })
                // Scrolled far away, a step comes back to it.
                try await wheel(scroll, of: model, to: 5000)
                try await press("j")
                #expect(number() == 13)
                try #require(await holds { showsCursor(model) })
                if let path = ProcessInfo.processInfo.environment["FIND_PNG"] {
                    let view = try #require(window.contentView)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                try await press("x", 7)
                #expect(model.selected == [a])

                try await press("\u{1B}", 53)
                #expect(model.cursor == nil)
                try await press("j")
                #expect(model.current == 1 && model.marked == b)
                // Folded away, a file takes the cursor with it.
                try await press("\r", 36)
                #expect(number() == 1 && model.cursor?.file == b)
                model.toggleFolded(b)
                #expect(model.cursor == nil)
            }
        }
    }

    /// Command-Backslash shows the marked file whole and back, with the line
    /// being read in its place, and a line far from any change takes a comment.
    @Test func aFileIsShownWholeToCommentOutsideTheDiff() async throws {
        let files: KeyValuePairs = ["a.txt": 6000, "b.txt": 90]
        let changed: Set = [100, 300, 5900]
        try await reviewed(files, line: { "row \($0)" + (changed.contains($0) ? " new" : "") }, before: { "row \($0)" }) { model, root in
            let (a, b) = (ReviewModel.key(root: root, path: "a.txt"), ReviewModel.key(root: root, path: "b.txt"))
            let brief = try #require(model.diffs[a])
            #expect(brief.lines.count < 60)
            try await shown(model) { window, scroll in
                @MainActor func press(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) async throws {
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                    if modifiers.contains(.command) { #expect(window.performKeyEquivalent(with: event)) } else { window.sendEvent(event) }
                    try await settled(scroll)
                }
                @MainActor func whole(_ isWhole: Bool) async throws {
                    try await press("\\", 42, .command)
                    try await wait { (model.diffs[a]?.lines.count ?? 0 > 5000) == isWhole }
                    try await settled(scroll)
                }
                window.makeKey()
                try await settled(scroll)
                try await press("j", 38)
                try await press("\r", 36)
                // The keys are listed as capitals, and work as those too.
                let first = model.cursor
                try await press("J", 38, .shift)
                #expect(first != nil && model.cursor != first)
                try await press("K", 40, .shift)
                #expect(model.cursor == first)
                while case .line(a, let id)? = model.cursor, model.diffs[a]?.lines[id].new != 300 { model.step(1) }
                try await settled(scroll)
                try #require(await holds { showsCursor(model) })
                let y = try #require(cursorTop(model))

                try await whole(true)
                #expect(model.whole == [a] && model.diffs[b]?.lines.count ?? 0 < 60)
                // All of its lines, past where a diff is cut.
                #expect(model.diffs[a]?.lines.filter { $0.new != nil }.count == 6000 && model.diffs[a]?.added == brief.added)
                try #require(await holds { cursorTop(model).map { abs($0 - y) < 2 } == true })
                guard case .line(a, let at)? = model.cursor else { return #expect(Bool(false), "no cursor") }
                #expect(model.diffs[a]?.lines[at].new == 300)
                if let path = ProcessInfo.processInfo.environment["FIND_PNG"] {
                    let view = try #require(window.contentView)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }

                for _ in 0..<200 { model.step(1) }
                try await press("c", 8)
                model.draftText = "this needs it too"
                model.saveDraft()
                try await settled(scroll)
                #expect(model.comments.map(\.line) == [500] && model.comments.map(\.code) == ["row 500"])
                #expect(ReviewComment.prompt(model.unsent).contains("a.txt:500 (not in your diff)\n> row 500\nthis needs it too"))
                // One the diff has, though the file is whole, is not said to be outside it.
                let all = try #require(model.diffs[a]?.lines)
                for (number, isOutside) in [(303, false), (304, true)] {
                    model.startComment(root: root, path: "a.txt", on: try #require(all.first { $0.new == number }))
                    model.draftText = "x"
                    model.saveDraft()
                    let comment = try #require(model.comments.last)
                    #expect(comment.isOutsideDiff == isOutside, "\(number)")
                    model.remove(comment)
                }
                // A new read keeps it whole.
                model.load(force: true)
                try await Task.sleep(for: .milliseconds(500))
                #expect(model.diffs[a]?.lines.count ?? 0 > 5000)

                // Back at the changes, the keys are at the nearest line, and the comment stays.
                try await whole(false)
                #expect(model.diffs[a] == brief && model.whole.isEmpty && model.comments.count == 1)
                guard case .line(a, let near)? = model.cursor else { return #expect(Bool(false), "no cursor") }
                #expect(brief.lines[near].new == 303)
                try #require(await holds { showsCursor(model) })
            }
        }
    }

    /// Command-Shift-Return sends what is written and what waits, and keeps it all while Claude is busy.
    @Test func aKeySendsTheCommentsWithTheOneBeingWritten() async throws {
        try await reviewed { old, root in
            let store = AgentStore()
            store.apply(AgentEvent(paneID: "p", name: "UserPromptSubmit"))
            let model = try #require(ReviewModel(saved: old.saved, store: store))
            var sent: [String] = []
            model.send = { text, _ in
                sent.append(text)
                return true
            }
            try await wait { model.diffs.count == 2 }
            let lines = try #require(model.diffs[ReviewModel.key(root: root, path: "a.txt")]?.lines.filter { $0.kind == .added })
            try await shown(model) { window, scroll in
                @MainActor func press() async throws {
                    let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
                    #expect(window.performKeyEquivalent(with: try #require(event)))
                    try await settled(scroll)
                }
                window.makeKey()
                try await settled(scroll)
                // Busy: the comment is kept, and nothing goes.
                model.startComment(root: root, path: "a.txt", on: lines[0])
                model.draftText = "first"
                try await settled(scroll)
                try await press()
                #expect(sent.isEmpty && model.draft == nil && model.unsent.map(\.text) == ["first"])

                store.apply(AgentEvent(paneID: "p", name: "Stop"))
                #expect(model.sendState == .ready)
                model.startComment(root: root, path: "a.txt", on: lines[1])
                model.draftText = "second"
                try await settled(scroll)
                try await press()
                #expect(sent.count == 1 && sent.first?.contains("first") == true && sent.first?.contains("second") == true)
                #expect(model.draft == nil && model.unsent.isEmpty && !model.turn.reviewed)
                // Nothing is left to send.
                try await press()
                #expect(sent.count == 1)
            }
            // The model does not keep it.
            withExtendedLifetime(store) {}
        }
    }

    /// A new width wraps the lines above anew, and the one being read stays.
    @Test func aResizedReviewStaysAtItsLine() async throws {
        try await reviewed(["a.txt": 400, "b.txt": 400], line: { "row \($0) " + String(repeating: "word ", count: $0 % 4 == 0 ? 30 : 5) }) { model, _ in
            try await shown(model) { window, scroll in
                try await settled(scroll)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 11_000))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await settled(scroll)
                let heights = DiffHeights()
                try #require(await holds { abs(model.view.offset - scroll.contentView.bounds.minY) < 1 && !lines(of: model, in: scroll, heights).isEmpty })
                for width in [560.0, 900, 640] {
                    let before = lines(of: model, in: scroll, heights)
                    let (line, y) = try #require(before.filter { $0.value >= 40 }.min { $0.value < $1.value })
                    window.setContentSize(NSSize(width: width, height: 500))
                    let isThere = await holds {
                        abs(scroll.frame.width - Self.room(in: width)) < 1 && lines(of: model, in: scroll, heights)[line].map { abs($0 - y) < 20 } == true
                    }
                    #expect(isThere, "\(width): \(line) went from \(y) to \(lines(of: model, in: scroll, heights)[line] ?? .nan)")
                }
                // A taller one has lines to its end.
                window.setContentSize(NSSize(width: 640, height: 1400))
                try #require(await holds { scroll.bounds.height > 600 && lines(of: model, in: scroll, heights).values.contains { $0 > scroll.bounds.height - 40 } })
            }
        }
    }

    /// A file asked for as the tab opens is gone to once every file has its place.
    @Test func aReviewOpensAtTheFileAskedFor() async throws {
        try await reviewed(["a.txt": 400, "b.txt": 400], line: { "row \($0)" }) { model, root in
            let again = try #require(ReviewModel(saved: model.saved, store: nil))
            again.show(ReviewModel.key(root: root, path: "b.txt"))
            #expect(!again.hasLoaded)
            try await shown(again) { _, scroll in
                let b = ReviewModel.key(root: root, path: "b.txt")
                try #require(await holds { isAt(b, again, scroll) && scroll.contentView.bounds.minY > 1000 && codeViews(in: scroll.documentView).contains { $0.key == b && $0.rows[0] != nil } })
            }
        }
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
            // Of the thousands there are, only those near the screen are made.
            let made = codeViews(in: pane.view).reduce(0) { $0 + $1.rows.count }
            #expect(made <= 120, "\(text): \(made) lines made")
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
    /// A new Claude in a pane numbers its turns from one again.
    @Test func aTurnOfANewSessionOpensItsOwnReview() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentStore(archive: dir)
        let app = AppDelegate(connections: ConnectionStore(secrets: NoSecrets(), fileURL: nil), agents: store)
        let window = TerminalWindowController(app: app)
        defer { window.window?.close() }
        window.newTab(directory: nil)
        func apply(_ name: String, _ session: String, prompt: String? = nil) {
            var event = AgentEvent(paneID: "p", name: name)
            event.sessionID = session
            event.prompt = prompt
            event.reason = name == "SessionStart" ? "startup" : nil
            store.apply(event)
        }
        func reviews() -> [ReviewPane] { window.panes.values.compactMap { $0 as? ReviewPane } }
        func shown() -> String? {
            (window.layout.selected.flatMap { window.panes[$0.activePane] } as? ReviewPane)?.model.turn.prompt
        }

        apply("SessionStart", "old")
        apply("UserPromptSubmit", "old", prompt: "first")
        window.openReview(of: "p", turn: 1, file: nil)
        #expect(shown() == "first")
        apply("SessionEnd", "old")
        // The turn is gone from the agents: its number is all there is to go by.
        window.openReview(of: "p", turn: 1, file: nil)
        #expect(shown() == "first" && reviews().count == 1)

        apply("SessionStart", "new")
        apply("UserPromptSubmit", "new", prompt: "second")
        #expect(store.roster["p"]?.turns.map(\.id) == [1])
        window.openReview(of: "p", turn: 1, file: nil)
        #expect(shown() == "second" && reviews().count == 2)
        // Each turn's review is still opened once.
        window.openReview(of: "p", turn: 1, file: nil)
        #expect(shown() == "second" && reviews().count == 2)
    }
    /// Saved starts are in whole seconds, so two can be equal.
    @Test func turnsSavedWithTheSameStartHaveReviewsOfTheirOwn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let turns = [("first", 1.2), ("second", 1.6)].enumerated().map { index, turn in
            Agent.Turn(
                id: index + 1, prompt: turn.0, sessionID: "s", promptID: turn.0, started: Date(timeIntervalSince1970: turn.1))
        }
        try TurnArchive(sessionID: "s", transcriptPath: nil, turns: turns).save(in: dir)
        let store = AgentStore(archive: dir)
        let app = AppDelegate(connections: ConnectionStore(secrets: NoSecrets(), fileURL: nil), agents: store)
        let window = TerminalWindowController(app: app)
        defer { window.window?.close() }
        window.newTab(directory: nil)
        var event = AgentEvent(paneID: "p", name: "SessionStart")
        event.sessionID = "s"
        event.reason = "resume"
        store.apply(event)
        try await wait { store.roster["p"]?.turns.count == 2 }
        let restored = try #require(store.roster["p"]?.turns)
        try #require(restored.count == 2 && restored[0].started == restored[1].started)

        for turn in restored + restored {
            window.openReview(of: "p", turn: turn.id, file: nil)
            let shown = window.layout.selected.flatMap { window.panes[$0.activePane] } as? ReviewPane
            #expect(shown?.model.turn.prompt == turn.prompt)
        }
        #expect(window.panes.values.count { $0 is ReviewPane } == 2)

        // A tab made again after a launch still knows which it is.
        let model = ReviewModel(agentPane: "p", turn: restored[1], agentTitle: "repo", store: store)
        let json = try JSONEncoder().encode(model.saved)
        let again = try #require(ReviewModel(saved: JSONDecoder().decode(ReviewModel.Saved.self, from: json), store: store))
        #expect(again.isReview(of: restored[1]) && !again.isReview(of: restored[0]))
    }
}
