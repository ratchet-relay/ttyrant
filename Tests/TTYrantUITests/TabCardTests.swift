import AppKit
import Testing

@testable import TTYrantKit
@testable import TTYrantUI

/// What the card under a tab says, and when the bar shows it.
@MainActor @Suite struct TabCardTests {
    private let now = Date(timeIntervalSinceReferenceDate: 1000)

    @Test func aTerminalsCardTellsOfItsCommand() {
        func card(_ phase: CommandStatus.Phase, program: String? = nil) -> TabCard {
            .terminal(title: "zsh", place: "~/work · main", command: phase, program: program, now: now)
        }
        let running = card(.running(since: now.addingTimeInterval(-72)), program: "npm")
        #expect(running.title == "zsh" && running.detail == "~/work · main")
        #expect(running.state == "Running" && running.tone == .quiet && running.lines == ["npm · 1m 12s"])

        let failed = card(.finished(exitCode: 2, took: 8))
        #expect(failed.state == "Failed" && failed.tone == .failure && failed.lines == ["Exit 2 · 8s"])
        // Control-C is the user stopping it, not a failure.
        let stopped = card(.finished(exitCode: 130, took: 8))
        #expect(stopped.state == "Finished" && stopped.tone == .success && stopped.lines == ["Took 8s"])

        // A shell that sends no marks still has a program in front.
        let unmarked = card(.idle, program: "vim")
        #expect(unmarked.state == "Running" && unmarked.lines == ["vim"])
        #expect(!card(.idle).hasStatus && !card(.idle, program: "").hasStatus)
    }

    @Test func anAgentsCardTellsWhatItDoesAndWhatItWaitsFor() {
        var agent = Agent(paneID: "pane", since: now)
        agent.state = .working
        agent.toolName = "Bash"
        agent.toolDetail = "swift test"
        agent.model = "Fable"
        agent.contextPercent = 41.6
        var card = TabCard.agent(agent, title: "Fix the bar", place: "~/work · main")
        #expect(card.title == "Fix the bar" && card.detail == "~/work · main")
        #expect(card.state == "Working" && card.tone == .quiet)
        #expect(card.lines == [agent.toolLine, "Fable · 42%"])

        agent.state = .blocked
        agent.approvals = [Agent.Approval(id: "1", toolName: "Bash", toolDetail: "rm -rf build", request: "rm -rf build")]
        card = .agent(agent, title: "Fix the bar", place: nil)
        #expect(card.state == "Needs permission" && card.tone == .blocked)
        #expect(card.lines.first == "Bash: rm -rf build" && card.detail == nil)

        agent.approvals = []
        agent.question = "Which\nbranch?"
        card = .agent(agent, title: "Fix the bar", place: nil)
        #expect(card.state == "Has a question" && card.lines.first == "Which branch?")

        agent.state = .done
        agent.question = nil
        agent.toolName = nil
        agent.toolDetail = nil
        agent.lastMessage = String(repeating: "word ", count: 100)
        card = .agent(agent, title: "Fix the bar", place: nil)
        #expect(card.state == "Ready" && card.tone == .done)
        #expect(card.lines.first?.count == TabCard.longestLine && card.lines.first?.hasSuffix("…") == true)
    }

    @Test func aSubagentsCardTellsHowLongItRanAndItsLastCall() {
        var subagent = Agent.Subagent(id: "a", type: "Explore", started: now.addingTimeInterval(-125))
        subagent.toolCount = 1
        var card = TabCard.subagent(subagent, now: now)
        // Its type is its title until its description is read.
        #expect(card.title == "Explore" && card.detail == "Subagent")
        #expect(card.state == "Running" && card.tone == .quiet && card.lines == ["2m 5s · 1 tool call"])

        subagent.description = "Find the tab bar"
        subagent.model = "Haiku"
        subagent.toolCount = 14
        subagent.tools = [Agent.ToolCall(id: 1, name: "Grep", detail: "TabBar", date: now, isSubagent: true)]
        subagent.ended = now.addingTimeInterval(-65)
        card = .subagent(subagent, now: now)
        #expect(card.title == "Find the tab bar" && card.detail == "Explore · Haiku")
        #expect(card.state == "Done" && card.tone == .done && card.lines == ["1m 0s · 14 tool calls", "Grep: TabBar"])
    }

    @Test func aQueryTabsCardTellsWhereItRunsAndWhatCameBack() {
        func card(
            title: String = "orders.sql", place: String? = "Localhost · shop", waiting: (label: String, elapsed: Duration)? = nil,
            lastRun: (text: String, outcome: TabCard.Run)? = nil
        ) -> TabCard {
            .query(title: title, kind: "Query", place: place, waiting: waiting, lastRun: lastRun)
        }
        // Before any run there is only where it runs.
        #expect(card() == TabCard(title: "orders.sql", detail: "Localhost · shop"))
        // A title that says where already is not said twice.
        #expect(card(title: "Localhost · shop").detail == "Query" && card(place: "").detail == "Query")

        var running = card(waiting: ("Running…", .milliseconds(200)), lastRun: ("3 rows · 12 ms", .finished))
        #expect(running.state == "Running" && running.tone == .quiet && running.lines.isEmpty)
        running = card(waiting: ("Connecting…", .seconds(65)))
        #expect(running.state == "Connecting" && running.lines == ["1 min 5 s"])

        let done = card(lastRun: ("3 rows · 12 ms", .finished))
        #expect(done.state == "Finished" && done.tone == .success && done.lines == ["3 rows · 12 ms"])
        let failed = card(lastRun: ("ERROR: relation \"order\" does not exist\nLINE 1", .failed))
        #expect(failed.state == "Failed" && failed.tone == .failure)
        // The user stopping it is no failure, as with Control-C in a terminal.
        let canceled = card(lastRun: ("Canceled.", .canceled))
        #expect(canceled.state == "Canceled" && canceled.tone == .quiet && canceled.lines == ["Canceled."])
        #expect(failed.lines == ["ERROR: relation \"order\" does not exist LINE 1"])

        let pane = QueryPane(settings: ["driver": "mysql", "url": "", "text": ""], appearance: Appearance())
        #expect(pane.card == TabCard(title: pane.title, detail: "Query"))
    }

    @Test func whereATabWorksIsItsDirectoryFromHomeAndItsBranch() {
        #expect(TabCard.place(directory: "/Users/me/work", branch: "main", home: "/Users/me") == "~/work · main")
        #expect(TabCard.place(directory: "/Users/me/work", branch: nil, home: "/Users/me") == "~/work")
        #expect(TabCard.place(directory: nil, branch: "main", home: "/Users/me") == nil)
    }

    private final class Cards: TabBarDelegate {
        var cards: [TabID: TabCard] = [:]
        var asked = 0
        func tabBar(_ bar: TabBarView, cardFor id: TabID) -> TabCard? {
            asked += 1
            return cards[id]
        }
        func tabBar(_ bar: TabBarView, select id: TabID) {}
        func tabBar(_ bar: TabBarView, close id: TabID) {}
        func tabBar(_ bar: TabBarView, move id: TabID, to index: Int) {}
        func tabBarNewTab(_ bar: TabBarView) {}
        func tabBarGoBack(_ bar: TabBarView) {}
        func tabBarGoForward(_ bar: TabBarView) {}
        func tabBarSearchTabs(_ bar: TabBarView) {}
        func tabBar(_ bar: TabBarView, tearOff id: TabID, at screenPoint: NSPoint) {}
        func tabBar(_ bar: TabBarView, give id: TabID, to target: TabBarView, at index: Int) {}
        func tabBar(_ bar: TabBarView, menuFor id: TabID) -> NSMenu? { nil }
        func tabBar(_ bar: TabBarView, hoverOutsideAt screenPoint: NSPoint?) {}
        func tabBar(_ bar: TabBarView, drop id: TabID, outsideAt screenPoint: NSPoint) -> Bool { false }
    }

    /// A bar in a window, with three tabs and the first selected.
    private func bar() -> (TabBarView, [TabBarItem], Cards, NSWindow) {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 300, width: 1200, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let bar = TabBarView(frame: NSRect(x: 0, y: 600 - TabBarView.height, width: 1200, height: TabBarView.height))
        window.contentView?.addSubview(bar)
        let cards = Cards()
        bar.delegate = cards
        let items = ["one", "two", "three"].map { TabBarItem(id: TabID(), title: $0) }
        for item in items { cards.cards[item.id] = TabCard(title: item.title, detail: "Terminal") }
        bar.update(items: items, selected: items[0].id)
        bar.layoutSubtreeIfNeeded()
        return (bar, items, cards, window)
    }

    @Test func theCardShowsUnderATabThatIsNotInView() throws {
        let (bar, items, cards, window) = bar()
        defer { bar.closeCard() }
        bar.showCard(for: items[1].id)
        #expect(bar.cardTab == items[1].id && bar.card == cards.cards[items[1].id])
        let frame = try #require(bar.cardFrame)
        let under = window.convertToScreen(bar.convert(bar.bounds, to: nil))
        #expect(frame.maxY <= under.minY && frame.width == TabCardPopup.width)
        // The second tab is to the right of the first.
        #expect(frame.minX >= under.minX + TabBarView.leadingInset + TabBarView.minimumTabWidth)

        // The tab in view has none: its tooltip is its title when the tab cuts that short.
        let tabs = bar.subviews.flatMap(\.subviews).filter { $0.accessibilityRole() == .radioButton }
        #expect(tabs.count == 3 && tabs.allSatisfy { $0.toolTip == nil })
        var long = items
        long[0].title = String(repeating: "a long title ", count: 10)
        long[1].title = long[0].title
        bar.update(items: long, selected: items[0].id)
        bar.layoutSubtreeIfNeeded()
        #expect(tabs.map(\.toolTip) == [long[0].title, nil, nil])
        bar.update(items: long, selected: items[1].id)
        #expect(tabs.map(\.toolTip) == [nil, long[0].title, nil])
        bar.update(items: items, selected: items[0].id)
        bar.layoutSubtreeIfNeeded()
        #expect(tabs.allSatisfy { $0.toolTip == nil })

        // Neither has a tab with nothing to say.
        bar.showCard(for: items[0].id)
        #expect(bar.cardTab == nil && bar.card == nil && bar.cardFrame == nil)
        cards.cards[items[2].id] = nil
        bar.showCard(for: items[2].id)
        #expect(bar.cardTab == nil)
    }

    @Test func aTabUnderThePointerThatIsNotInViewHasAShape() throws {
        let (bar, _, _, _) = bar()
        let tabs = bar.subviews.flatMap(\.subviews).filter { $0.accessibilityRole() == .radioButton }
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(
                NSEvent.enterExitEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                    trackingNumber: 0, userData: nil))
        }
        /// The color beside a tab's icon, clear of its text.
        func color(of tab: NSView) throws -> NSColor? {
            let image = try #require(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
            bar.cacheDisplay(in: bar.bounds, to: image)
            let place = tab.convert(NSPoint(x: 12, y: tab.bounds.midY), to: bar)
            let scale = CGFloat(image.pixelsWide) / bar.bounds.width
            return image.colorAt(x: Int(place.x * scale), y: Int((bar.bounds.height - place.y) * scale))
        }
        let plain = try color(of: tabs[1])
        try tabs[1].mouseEntered(with: event(.mouseEntered))
        #expect(try color(of: tabs[1]) != plain)
        try tabs[1].mouseExited(with: event(.mouseExited))
        #expect(try color(of: tabs[1]) == plain)
        bar.closeCard()

        // The selected tab has its shape already, and the pointer does not change it.
        let chosen = try color(of: tabs[0])
        try tabs[0].mouseEntered(with: event(.mouseEntered))
        #expect(try color(of: tabs[0]) == chosen)
        try tabs[0].mouseExited(with: event(.mouseExited))
    }

    @Test func theCardOnShowFollowsTheTab() {
        let (bar, items, cards, _) = bar()
        defer { bar.closeCard() }
        bar.showCard(for: items[1].id)
        let asked = cards.asked

        // A change to the tabs asks again what the card says.
        cards.cards[items[1].id]?.state = "Running"
        bar.update(items: items, selected: items[0].id)
        #expect(cards.asked == asked + 1 && bar.card?.state == "Running")

        // Selected, it has no card; gone, neither.
        bar.update(items: items, selected: items[1].id)
        #expect(bar.cardTab == nil)
        bar.showCard(for: items[2].id)
        bar.update(items: Array(items.prefix(2)), selected: items[1].id)
        #expect(bar.cardTab == nil && bar.card == nil)

        // With no card on show nothing is asked.
        let before = cards.asked
        bar.update(items: items, selected: items[0].id)
        #expect(cards.asked == before)
    }

    @Test func aWindowsTabsSayWhereTheyWorkAndOnWhichBranch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "ref: refs/heads/feature/card\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)

        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        let controller = TerminalWindowController(app: app, docks: [:])
        defer { controller.layout.tabs.forEach { controller.tabBar(controller.tabBar, close: $0.id) } }
        controller.newTab(directory: root.path)
        controller.newTab(directory: "/tmp")
        let first = try #require(controller.layout.tabs.first)
        func asked() -> TabCard? { controller.tabBar(controller.tabBar, cardFor: first.id) }
        // The branch is read off the main thread: the card says it once that is done.
        #expect(asked()?.detail?.contains("feature/card") == false)
        await waitUntil { asked()?.detail?.contains("feature/card") == true }
        let card = try #require(asked())
        // The kernel names the directory through `/private`, so only its end is sure.
        #expect(card.detail?.hasSuffix("\(root.lastPathComponent) · feature/card") == true && !card.title.isEmpty)
        #expect(controller.tabBar(controller.tabBar, cardFor: TabID()) == nil)

        // The bar shows it for the tab that is not in view.
        controller.window?.layoutIfNeeded()
        controller.tabBar.showCard(for: first.id)
        #expect(controller.tabBar.card == card)
        controller.tabBar.closeCard()
    }

    @Test func theCardSaysItInTheColorOfTheState() {
        let popup = TabCardPopup()
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 300, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { popup.close() }
        var card = TabCard(title: "Fix the bar", detail: "~/work · main", state: "Needs permission", tone: .blocked)
        card.lines = ["Bash: rm -rf build", "Fable · 42%"]
        let anchor = NSRect(x: 300, y: 600, width: 200, height: 44)
        popup.show(card, under: anchor, of: window, font: .systemFont(ofSize: 13))
        #expect(popup.texts == ["Fix the bar", "~/work · main", "Needs permission", "Bash: rm -rf build", "Fable · 42%"])
        #expect(popup.stateColor == NSColor.part(.blocked))
        let tall = popup.frame?.height ?? 0

        // With nothing to say of what it does, the card is only what the tab is.
        popup.show(TabCard(title: "Fix the bar", detail: "Terminal"), under: anchor, of: window, font: .systemFont(ofSize: 13))
        #expect(popup.texts == ["Fix the bar", "Terminal"] && popup.stateColor == nil)
        #expect((popup.frame?.height ?? 0) < tall && popup.frame?.maxY == anchor.minY - 4)

        popup.close()
        #expect(!popup.isOpen && popup.frame == nil)
    }
}
