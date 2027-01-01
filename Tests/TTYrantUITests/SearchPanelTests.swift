import AppKit
import FakeGitHubAPI
import PluginKit
import SwiftTerm
import Testing
import TerminalEngine
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct SearchPanelTests {
    /// Answers from a list at once, and from another when let go.
    private final class Source: SearchSource {
        var quick: [SearchResult] = []
        var slow: [SearchResult] = []
        var gate: CheckedContinuation<Void, Never>?
        var waits = false
        var canceled = 0
        var comesLast = false

        func results(for query: SearchQuery) -> [SearchResult] { quick }
        func slowResults(for query: SearchQuery) async -> [SearchResult] {
            if waits { await withCheckedContinuation { gate = $0 } }
            if Task.isCancelled { canceled += 1 }
            return slow
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    private func result(_ id: String, _ rank: SearchScore.Rank = .name, open: @escaping @MainActor () -> Void = {}) -> SearchResult {
        SearchResult(id: id, title: id, detail: "", score: SearchScore(rank), icon: .search, kind: "", open: open)
    }

    private func wait(until done: () -> Bool) async throws {
        await waitUntil(done)
        #expect(done())
    }

    @Test func theBestComesFirstAndEachPlaceOnce() {
        let ranked = SearchModel.ranked([result("a"), result("b", .text), result("c", .pullRequest), result("a", .text), result("d")])
        #expect(ranked.map(\.id) == ["c", "a", "d", "b"])
    }

    @Test func lateResultsLeaveTheHighlightedRowInPlace() async throws {
        let source = Source()
        source.quick = [result("a"), result("b"), result("c", .text)]
        source.slow = [result("late", .pullRequest), result("later", .text), result("a")]
        let model = SearchModel(prompt: "", sources: [source])
        source.waits = true
        model.query = "x"
        model.move(1)
        try await wait { source.gate != nil }
        #expect(model.isSearching)
        source.gate?.resume()
        try await wait { !model.isSearching }
        #expect(model.results.map(\.id) == ["a", "b", "late", "c", "later"])
        #expect(model.highlighted == "b")
    }

    /// What comes last waits, or the others' would have to go below it.
    @Test func theLastSourceWaitsForTheOthers() async throws {
        let last = Source(), other = Source()
        last.comesLast = true
        last.slow = [result("output", .output)]
        other.slow = [result("text", .text)]
        other.waits = true
        let model = SearchModel(prompt: "", sources: [last, other])
        model.query = "x"
        try await wait { other.gate != nil }
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.results.isEmpty)
        other.gate?.resume()
        try await wait { !model.isSearching }
        #expect(model.results.map(\.id) == ["text", "output"])
        #expect(model.highlighted == "text")
    }

    @Test func outputListsAFewOfEachPaneAndTheRestWhenAsked() async throws {
        let counter = Counter()
        func terminal(_ pane: String, _ count: Int) -> SearchableTerminal {
            SearchableTerminal(pane: pane, title: "me@mac:~/\(pane)", workspace: "Work") {
                counter.add()
                return (0..<count).reversed().map { TerminalLine(text: "\($0) error", row: $0) }
            }
        }
        var revealed: (pane: String, line: TerminalLine, range: Range<Int>)?
        let source = OutputSearchSource(terminals: [terminal("a", 10), terminal("b", 4), terminal("c", 600)]) {
            revealed = ($0, $1, $2)
        }
        let model = SearchModel(prompt: "", sources: [source])
        var opened: [String] = []
        model.onOpen = { opened.append($0.id); $0.open() }
        model.query = "error"
        try await wait { !model.isSearching }
        #expect(model.results.map(\.title) == [
            "9 error", "8 error", "7 error", "Show all 10 matches", "3 error", "2 error", "1 error", "0 error",
            "599 error", "598 error", "597 error", "Show the latest 500 matches",
        ])
        #expect(model.results[0].detail == "~/a · Work")
        model.move(3)
        model.openHighlighted()
        // The panel stays, with the rest in the row's place.
        #expect(opened.isEmpty)
        #expect(model.results.prefix(11).map(\.title) == (0..<10).reversed().map { "\($0) error" } + ["3 error"])
        #expect(model.highlighted == "output:a:6")
        model.openHighlighted()
        #expect(opened == ["output:a:6"])
        #expect(revealed?.pane == "a" && revealed?.line.row == 6 && revealed?.range == 2..<7)

        model.query = "599 err"
        try await wait { !model.isSearching }
        #expect(model.results.map(\.title) == ["599 error"])
        // The panes were read once, for the first query.
        #expect(counter.count == 3)
    }

    @Test func aNewQueryCancelsTheLast() async throws {
        let source = Source()
        source.slow = [result("old")]
        source.waits = true
        let model = SearchModel(prompt: "", sources: [source])
        model.query = "x"
        try await wait { source.gate != nil }
        let gate = source.gate
        source.waits = false
        source.slow = [result("new")]
        model.query = "xy"
        try await wait { !model.isSearching }
        source.slow = [result("old")]
        gate?.resume()
        try await wait { source.canceled == 1 }
        #expect(model.results.map(\.id) == ["new"])
        #expect(model.highlighted == "new")
    }

    @Test func arrowsPointerAndReturn() {
        let source = Source()
        var opened: String?
        source.quick = ["a", "b", "c"].map { result($0) }
        let model = SearchModel(prompt: "", sources: [source], highlighting: "b")
        model.onOpen = { opened = $0.id }
        #expect(model.highlighted == "b")
        model.move(5)
        #expect(model.highlighted == "c")
        model.move(-5)
        #expect(model.highlighted == "a")
        // A row that comes under a pointer lying still is not chosen.
        let place = NSPoint(x: -5000, y: 1)
        model.hover("c", pointer: place)
        #expect(model.highlighted == "c")
        model.move(-1)
        model.hover("c", pointer: place)
        #expect(model.highlighted == "b")
        model.openHighlighted()
        #expect(opened == "b")
    }

    @Test func tabsAreFoundByTitleAndDirectory() {
        var revealed: String?
        let home = NSHomeDirectory()
        let source = TabSearchSource(
            tabs: [
                SearchableTab(pane: "1", title: "wfitch@mac:~/ratchet-ui", kind: .terminal, workspace: "Work", directories: [home + "/ratchet-ui"]),
                SearchableTab(pane: "2", title: "vim", kind: .terminal, workspace: "Work", directories: [home + "/a", home + "/other"]),
                SearchableTab(pane: "3", title: "Localhost · rehustle", kind: .query, workspace: "Data", directories: []),
            ]) { revealed = $0 }
        func found(_ text: String) -> [String] { source.results(for: SearchQuery(text)).map(\.title) }
        #expect(found("").count == 3)
        #expect(found("RATCHET") == ["~/ratchet-ui"])
        #expect(found("vim other") == ["vim"])
        #expect(found("local hust") == ["Localhost · rehustle"])
        // The hidden user and host do not match.
        #expect(found("wfitch@").isEmpty)
        let vim = source.results(for: SearchQuery("other"))[0]
        #expect(vim.detail == "~/other · Work")
        vim.open()
        #expect(revealed == "2")
    }

    @Test func aTabsTitleDropsTheShellsUserAndHost() {
        #expect(TabSearchSource.title("wfitch@Wills-MacBook-Pro:~/tmp") == "~/tmp")
        #expect(TabSearchSource.title("wfitch@Wills-MacBook-Pro: ~") == "~")
        // Not a shell's prefix: left alone.
        #expect(TabSearchSource.title("Localhost · rehustle") == "Localhost · rehustle")
        #expect(TabSearchSource.title("fix the bar: scrolling") == "fix the bar: scrolling")
        #expect(TabSearchSource.title("mail me@example.com: now") == "mail me@example.com: now")
        #expect(TabSearchSource.title("me@host:") == "me@host:")
    }

    /// A past session is found by its pull request and texts until a pane
    /// takes it up, when the agent is found in its place.
    @Test func pastSessionsAreThoseNoPaneHolds() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = UUID().uuidString.lowercased()
        let transcript = dir.appendingPathComponent("t.jsonl")
        try Data(#"{"type":"ai-title","aiTitle":"Build the panel"}"#.utf8).write(to: transcript)
        let archive = dir.appendingPathComponent("turns")
        let turn = Agent.Turn(id: 1, prompt: "drop the popover", sessionID: session, started: Date(timeIntervalSince1970: 1))
        let url = "https://github.com/o/r/pull/166"
        try TurnArchive(sessionID: session, transcriptPath: transcript.path, turns: [turn], pullRequests: [url]).save(in: archive)
        // One whose transcript is gone cannot be resumed.
        try TurnArchive(sessionID: UUID().uuidString, transcriptPath: "/gone", turns: [turn], pullRequests: [url]).save(in: archive)

        let store = AgentStore(archive: archive)
        var resumed: String?
        var at: PastTurn?
        func source() -> PastSessionSearchSource { PastSessionSearchSource(store: store) { (resumed, at) = ($0.id, $1) } }
        let past = source()
        #expect(past.results(for: SearchQuery("166")).isEmpty)
        let late = await past.slowResults(for: SearchQuery("166"))
        #expect(late.map(\.title) == ["Build the panel"])
        #expect(late.first?.score.rank == .pullRequest)
        #expect(past.results(for: SearchQuery("166")).count == 1)
        #expect(past.results(for: SearchQuery("")).isEmpty)
        let asked = await past.slowResults(for: SearchQuery("popover"))
        #expect(asked.count == 1)
        asked.first?.open()
        #expect(at == PastTurn(session: session, started: turn.started, query: SearchQuery("popover")))
        // Found by its pull request: only resumed.
        late.first?.open()
        #expect(resumed == session && at == nil)

        store.apply(try #require(AgentEvent(
            paneID: "p", payload: Data(#"{"hook_event_name":"SessionStart","source":"resume","session_id":"\#(session)"}"#.utf8))))
        #expect(await source().slowResults(for: SearchQuery("166")).isEmpty)
        try await wait { store.roster["p"]?.turns.isEmpty == false }
        var revealed: String?
        var shown: FoundTurn?
        let agents = AgentSearchSource(store: store) { (revealed, shown) = ($0, $1) }
        let said = await agents.slowResults(for: SearchQuery("popover"))
        #expect(said.count == 1)
        // Found in what was asked: the turn is shown, not only the pane.
        said.first?.open()
        #expect(shown == FoundTurn(pane: "p", turn: 1, query: SearchQuery("popover")))
        agents.results(for: SearchQuery("166")).first?.open()
        #expect(revealed == "p" && shown == nil)
    }

    /// The turn found in a past session is shown once the pane that resumes
    /// it has its turns, whatever their numbers there, and only once.
    @Test(arguments: [true, false]) func aPastTurnIsAwaited(staying: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = UUID().uuidString.lowercased()
        let turn = Agent.Turn(id: 1, prompt: "drop the popover", sessionID: session, started: Date(timeIntervalSince1970: 1))
        try TurnArchive(sessionID: session, transcriptPath: nil, turns: [turn]).save(in: dir)
        let store = AgentStore(archive: dir)
        let model = AgentsPanelModel(store: store)
        let query = SearchQuery("popover")
        model.activePane = "p"
        model.wait(for: PastTurn(session: session, started: turn.started, query: query), in: "p")
        #expect(model.takeAwaited() == nil)

        func apply(_ fields: [String: Any]) throws {
            let payload = try JSONSerialization.data(withJSONObject: fields)
            store.apply(try #require(AgentEvent(paneID: "p", payload: payload)))
        }
        // A turn asked before the saved ones are back takes the number.
        try apply(["hook_event_name": "SessionStart", "source": "resume", "session_id": session])
        try apply(["hook_event_name": "UserPromptSubmit", "prompt": "go on", "session_id": session])
        #expect(store.roster["p"]?.turns.map(\.id) == [1])
        #expect(model.takeAwaited() == nil)
        try await wait { store.roster["p"]?.turns.count == 2 }
        let id = try #require(store.roster["p"]?.turns.first).id
        #expect(id != 1)

        if !staying { model.activePane = "elsewhere" }
        #expect(model.takeAwaited() == (staying ? FoundTurn(pane: "p", turn: id, query: query) : nil))
        model.activePane = "p"
        #expect(model.takeAwaited() == nil)
    }

    /// Its finished turns removed and then a `/clear`: the session is still
    /// found by its pull request, and resumed, not looked for in the pane.
    @Test func aSessionWhoseTurnsWereRemovedIsStillFound() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent("t.jsonl")
        try Data(#"{"type":"ai-title","aiTitle":"Build the panel"}"#.utf8).write(to: transcript)
        let session = UUID().uuidString.lowercased()
        let store = AgentStore(archive: dir.appendingPathComponent("turns"))
        store.connect(FakeGitHub(pulls: { _ in [] }).client())
        func apply(_ fields: [String: Any]) throws {
            let payload = try JSONSerialization.data(withJSONObject: fields)
            store.apply(try #require(AgentEvent(paneID: "p", payload: payload)))
        }
        try apply(["hook_event_name": "SessionStart", "source": "startup", "session_id": session, "transcript_path": transcript.path])
        try apply(["hook_event_name": "UserPromptSubmit", "prompt": "drop the popover", "session_id": session])
        try apply([
            "hook_event_name": "PostToolUse", "tool_name": "Bash", "session_id": session,
            "tool_input": ["command": "gh pr create"], "tool_response": ["stdout": "https://github.com/o/r/pull/166"],
        ])
        try #require(await waitUntil { store.roster["p"]?.pullRequests.isEmpty == false })
        try apply(["hook_event_name": "Stop", "session_id": session])
        store.saveNow(synchronously: true)
        #expect(store.removeFinishedTurns() == 1)
        try apply(["hook_event_name": "SessionStart", "source": "clear", "session_id": UUID().uuidString])
        store.saveNow(synchronously: true)

        #expect(AgentSearchSource(store: store) { _, _ in }.results(for: SearchQuery("166")).isEmpty)
        let past = PastSessionSearchSource(store: store) { _, _ in }
        let found = await past.slowResults(for: SearchQuery("166"))
        #expect(found.map(\.id) == ["session:" + session])
        #expect(found.first?.title == "Build the panel")
        #expect(found.first?.detail.hasSuffix("Opened PR 166 in r") == true)
        // What was asked is gone with the turn.
        #expect(await past.slowResults(for: SearchQuery("popover")).isEmpty)
    }

    /// A pull request goes on in a new session after a `/clear`, its opener's
    /// turns removed: the pane comes first, before anything is pushed from it.
    @Test func thePaneThatGoesOnWithAPullRequestComesBeforeItsOpener() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for arguments in [
            ["init", "--quiet", "-b", "feature"],
            ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "--quiet", "--allow-empty", "-m", "a"],
        ] { try #require(Git.run(arguments, in: repo.path) != nil) }
        let transcript = dir.appendingPathComponent("t.jsonl")
        try Data(#"{"type":"ai-title","aiTitle":"Build the panel"}"#.utf8).write(to: transcript)
        let (old, new) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        let url = "https://github.com/o/r/pull/166"
        let archive = dir.appendingPathComponent("turns")
        try TurnArchive(
            sessionID: old, transcriptPath: transcript.path, turns: [], pullRequests: [url], openedPullRequests: [url: true]
        ).save(in: archive)

        let store = AgentStore(archive: archive)
        store.set(pullPlugins: ["github"])
        for (source, session) in [("startup", old), ("clear", new)] {
            let fields = ["hook_event_name": "SessionStart", "source": source, "session_id": session, "cwd": repo.path]
            store.apply(try #require(AgentEvent(paneID: "p", payload: JSONSerialization.data(withJSONObject: fields))))
        }
        try await wait { store.git["p"]?.branchName == "feature" }
        let folder = try #require(store.git["p"]?.root)
        let pull = PullRequest(number: 166, title: "T", url: url, state: .open)
        let report = PullRequestReport(branches: [
            .init(folder: folder, name: "feature", isPushed: true, answer: .init(pull: pull, asked: Date()))
        ])
        try store.take(
            PluginUpdate(role: "pulls", content: PullRequestUpdate(report: report).content()), from: "github", name: "GitHub")
        #expect(store.roster["p"]?.pullRequests.isEmpty == true)

        let past = PastSessionSearchSource(store: store) { _, _ in }
        _ = await past.slowResults(for: SearchQuery("166"))
        let model = SearchModel(prompt: "", query: "166", sources: [past, AgentSearchSource(store: store) { _, _ in }])
        defer { model.cancel() }
        #expect(model.results.map(\.id) == ["pane:p", "session:" + old])
        #expect(model.highlighted == "pane:p")
    }

    @Test func thePanelTakesTheKeyboardAndGrowsWithItsList() {
        #expect(SearchPanel.height(rows: 0) == SearchPanel.height(rows: 1))
        #expect(SearchPanel.height(rows: 50) == SearchPanel.height(rows: SearchPanel.visibleRows))
        let source = Source()
        var opened = false
        source.quick = [result("a") { opened = true }, result("b")]
        let model = SearchModel(prompt: "", sources: [source])
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let panel = SearchPanel()
        panel.show(model, over: parent)
        #expect(panel.isOpen)
        let window = parent.childWindows?.first
        #expect(window?.canBecomeKey == true)
        #expect(window?.frame.height == SearchPanel.height(rows: 2))
        model.openHighlighted()
        #expect(opened)
        #expect(!panel.isOpen)
        #expect(parent.childWindows?.isEmpty != false)
    }

    /// The tab bar's count opens the panel, and a second Cmd-P or any
    /// action of the window's puts it away; closing it closes no pane.
    @Test func theWindowOpensItAndCommandWOnlyClosesIt() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newQueryTab()
        controller.newQueryTab()
        let tabs = controller.searchableTabs()
        #expect(tabs.count == 2)
        #expect(tabs.allSatisfy { $0.kind == .query })
        func children() -> Int { controller.window?.childWindows?.count ?? 0 }
        controller.tabBarSearchTabs(controller.tabBar)
        #expect(children() == 1)
        app.perform(.closePane)
        #expect(children() == 0)
        #expect(controller.searchableTabs().count == 2)
        controller.tabBarSearchTabs(controller.tabBar)
        app.perform(.search)
        #expect(children() == 0)
    }

    @Test func theResultsPaneIsMarkedForAMoment() async throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newQueryTab()
        let name = try #require(controller.activePaneName)
        let view = try #require(controller.activePane?.view)
        func marks() -> Int { view.subviews.count { $0 is FoundMark } }
        #expect(!controller.markFound(pane: "elsewhere", title: "a", detail: ""))
        #expect(controller.markFound(pane: name, title: "a", detail: "b"))
        #expect(controller.markFound(pane: name, title: "c", detail: "d"))
        #expect(marks() == 1)
        let mark = try #require(view.subviews.first { $0 is FoundMark })
        // Clicks go through to the pane.
        #expect(mark.hitTest(NSPoint(x: 5, y: 5)) == nil)
        try await wait { marks() == 0 }
    }

    /// The whole way in a real window: output in a tab out of sight is
    /// found, and its tab comes forward with the match selected.
    @Test func outputInAnotherTabIsShownSelected() async throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        let name = try #require(controller.activePaneName)
        let pane = try #require(controller.terminalPane(named: name))
        pane.engine.feed(Array("\r\nfirst xyzzy here\r\n".utf8)[...])
        controller.newQueryTab()
        #expect(controller.activePaneName != name)
        let source = OutputSearchSource(terminals: controller.searchableTerminals()) { pane, line, range in
            #expect(controller.reveal(range, of: line, in: pane))
        }
        let found = await source.slowResults(for: SearchQuery("xyzzy"))
        #expect(found.map(\.title) == ["first xyzzy here"])
        try #require(found.first).open()
        #expect(controller.activePaneName == name)
        #expect((pane.engine.view as? TerminalView)?.getSelection() == "xyzzy")
    }

    /// Far up the scrollback of a tab out of sight: it must still be on
    /// screen and selected once the window has settled.
    @Test func outputFarUpInAnotherTabStaysInView() async throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.window?.makeKeyAndOrderFront(nil)
        controller.newTab(directory: nil)
        let name = try #require(controller.activePaneName)
        let pane = try #require(controller.terminalPane(named: name))
        try await Task.sleep(for: .seconds(1))
        let text = (0..<1_000).map { $0 == 300 ? "the triage line\r\n" : "filler \($0)\r\n" }.joined()
        pane.engine.feed(Array(text.utf8)[...])
        controller.newQueryTab()
        controller.window?.setContentSize(NSSize(width: 700, height: 500))
        try await Task.sleep(for: .milliseconds(300))
        let source = OutputSearchSource(terminals: controller.searchableTerminals()) { pane, line, range in
            #expect(controller.reveal(range, of: line, in: pane))
        }
        let found = await source.slowResults(for: SearchQuery("triage"))
        try #require(found.first).open()
        let view = try #require(pane.engine.view as? TerminalView)
        func shown() -> Bool { view.visibleRowsText(0..<200).contains { $0.contains("triage") } }
        #expect(shown(), "at once")
        #expect(view.getSelection() == "triage")
        try await Task.sleep(for: .seconds(1))
        #expect(shown(), "after a second")
        #expect(view.getSelection() == "triage")
    }

    /// A long reply is unfolded and scrolled to its words, which are marked.
    /// So is one far down a long session, whose card was not built yet.
    @Test(arguments: [0, 60]) func aFoundTurnIsUnfoldedAtItsWords(laterTurns: Int) async throws {
        let store = AgentStore(archive: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        func apply(_ fields: [String: Any]) throws {
            let payload = try JSONSerialization.data(withJSONObject: fields)
            store.apply(try #require(AgentEvent(paneID: "p", payload: payload)))
        }
        let session = UUID().uuidString
        try apply(["hook_event_name": "SessionStart", "source": "startup", "session_id": session])
        for (prompt, reply) in [
            ("first", (0..<60).map { $0 == 40 ? "- item to **triage** in it" : "- filler \($0)" }.joined(separator: "\n")),
            ("second", "nothing here"),
        ] + (0..<laterTurns).map({ ("later \($0)", "nothing here either") }) {
            try apply(["hook_event_name": "UserPromptSubmit", "prompt": prompt, "session_id": session])
            try apply(["hook_event_name": "Stop", "session_id": session, "last_assistant_message": reply])
        }
        let turns = try #require(store.roster["p"]?.turns)
        #expect(turns.first?.message?.contains("triage") == true)
        let model = AgentsPanelModel(store: store)
        model.activePane = "p"
        let view = AgentDetailView.hosted(model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        func yellow() throws -> Int {
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            if let path = ProcessInfo.processInfo.environment["FOUND_PNG"] {
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            var count = 0
            for x in stride(from: 0, to: image.pixelsWide, by: 2) {
                for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                        color.redComponent > 0.9, color.greenComponent > 0.85, color.blueComponent < 0.4 { count += 1 }
                }
            }
            return count
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try yellow() == 0)
        model.show(FoundTurn(pane: "p", turn: try #require(turns.first).id, query: SearchQuery("triage")))
        var seen = 0
        let began = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(100))
        try await waitUntil(every: .milliseconds(100)) {
            seen = try yellow()
            return seen > 0
        }
        if seen == 0 {
            // It has failed where nobody can look: say what there was to see.
            let waited = ContinuousClock.now - began
            func scrolls(in view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
            }
            // What stays in place over the cards, and the cards.
            func place() -> String {
                scrolls(in: view).map { "showing \($0.contentView.bounds) of \($0.documentView?.frame.size ?? .zero)" }
                    .joined(separator: " and ")
            }
            let before = place()
            try await Task.sleep(for: .seconds(2))
            let late = try yellow()
            Issue.record("""
                No marked words after \(waited), \(before); two seconds later \(late), \(place()). \
                Found is \(model.found == nil ? "gone" : "set"), the window is \(window.isVisible ? "" : "not ")visible.
                """)
        }
        model.activePane = "elsewhere"
        #expect(model.found == nil)
    }
}
