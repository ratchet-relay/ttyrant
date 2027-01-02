import AppKit
import DatabaseDriver
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct PlanGraphTests {
    /// Sort ← join ← (orders, hash ← users).
    static let plan = QueryPlan(steps: [
        .init(.sort, name: "Sort", cost: 1000, rowCount: 1200, ownCost: 50, totalRows: 1200, steps: [
            .init(
                .join, name: "Hash Join", cost: 950, rowCount: 1200, ownCost: 200, totalRows: 1200,
                details: [.init("Hash Cond", "(o.user_id = u.id)")],
                steps: [
                    .init(.scan, name: "Seq Scan", table: "orders", schema: "public", cost: 710, rowCount: 48000, ownCost: 710,
                          totalRows: 48000, details: [.init("Filter", "(total > 100)")]),
                    .init(.other, name: "Hash", cost: 40, rowCount: 300, ownCost: 10, totalRows: 300, steps: [
                        .init(.indexLookup, name: "Index Scan", table: "users", index: "users_pkey", cost: 30, rowCount: 300, ownCost: 30,
                              totalRows: 300),
                    ]),
                ])
        ])
    ])

    private func pane(_ plan: QueryPlan = plan, width: CGFloat = 1100, height: CGFloat = 400) -> PlanPane {
        let pane = PlanPane(defaults: nil)
        pane.frame = NSRect(x: 0, y: 0, width: width, height: height)
        pane.apply(font: .systemFont(ofSize: 12), text: .white, background: .black, fill: .darkGray)
        pane.show(plan)
        pane.layoutSubtreeIfNeeded()
        return pane
    }

    @Test func rowsFlowToTheRight() throws {
        let graph = PlanGraph(Self.plan)
        #expect(graph.nodes.map(\.step.name) == ["Sort", "Hash Join", "Seq Scan", "Hash", "Index Scan"])
        for node in graph.nodes {
            guard let parent = node.parent else { continue }
            #expect(try #require(graph.frames[node.id]).maxX < #require(graph.frames[parent]).minX)
        }
        let frames = Array(graph.frames.values)
        for (index, frame) in frames.enumerated() {
            #expect(CGRect(origin: .zero, size: graph.size).contains(frame))
            #expect(!frames[(index + 1)...].contains { $0.intersects(frame) })
        }
    }

    @Test func theCostliestStepsComeFirst() {
        let graph = PlanGraph(Self.plan)
        #expect(graph.costliest() == [2, 1, 0])
        #expect(graph.nodes[2].share == 0.71)
        #expect(PlanGraph(QueryPlan(steps: [.init(.scan, name: "x")])).costliest().isEmpty)
    }

    @Test func aFoldedStepSpeaksForThoseInsideIt() throws {
        var graph = PlanGraph(Self.plan)
        graph.toggle(1)
        #expect(Set(graph.frames.keys) == [0, 1] && graph.nodes[1].stepsInside == 3)
        #expect(abs(try #require(graph.shownShare(1)) - 0.95) < 0.0001)
        #expect(graph.shown(4) == 1)
        graph.reveal(4)
        #expect(graph.frames.count == 5 && graph.folded.isEmpty)
        graph.toggle(4)
        #expect(graph.folded.isEmpty)
    }

    @Test func moreRowsMakeAThickerLine() {
        let graph = PlanGraph(Self.plan)
        #expect(graph.lineWidth(from: 2) == 8)
        #expect(graph.lineWidth(from: 1) < 8 && graph.lineWidth(from: 1) > graph.lineWidth(from: 4))
        #expect(PlanGraph(QueryPlan(steps: [.init(.scan, name: "x")])).lineWidth(from: 0) == 1)
    }

    @Test func theArrowKeysFollowTheLines() {
        let view = pane().graphView
        view.move(.left)
        #expect(view.selected == 0)
        view.move(.left)
        view.move(.left)
        #expect(view.selected == 2)
        view.move(.down)
        #expect(view.selected == 3)
        view.move(.left)
        view.move(.left)
        #expect(view.selected == 4)
        view.move(.right)
        #expect(view.selected == 3)
    }

    @Test func aStepPickedIsDescribedBesideTheGraph() {
        let pane = pane()
        #expect(pane.detailText.string.isEmpty)
        let whole = pane.graphScroll.frame.width
        pane.costliest.onPick?(2)
        #expect(pane.graphView.selected == 2)
        #expect(pane.graphScroll.frame.width < whole)
        for text in ["Seq Scan", "public.orders", "71%", "~48,000", "(total > 100)"] { #expect(pane.detailText.string.contains(text)) }
        // Folding what it is in picks the step that now stands for it.
        pane.graphView.toggle(1)
        #expect(pane.graphView.selected == 1)
        pane.graphView.select(nil)
        #expect(pane.graphScroll.frame.width == whole)
        pane.show(nil)
        #expect(pane.graphView.graph.nodes.isEmpty)
    }

    @Test func adviceIsWithItsStep() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let pane = PlanPane(defaults: nil, pasteboard: pasteboard)
        pane.frame = NSRect(x: 0, y: 0, width: 1100, height: 400)
        pane.apply(font: .systemFont(ofSize: 12), text: .white, background: .black, fill: .darkGray)
        let sql = "CREATE INDEX ON public.orders (total);"
        pane.show(Self.plan, advice: [2: PlanAdvice(reason: "An index may help.", sql: sql)])
        pane.layoutSubtreeIfNeeded()
        var opened: [String] = []
        pane.onOpenSQL = { opened.append($0) }
        #expect(pane.copyButton.isHidden)
        pane.go(to: 2)
        pane.layoutSubtreeIfNeeded()
        #expect(pane.detailText.string.hasPrefix("Advice\nAn index may help.\n\(sql)\n"))
        #expect(!pane.copyButton.isHidden && pane.bounds.contains(pane.openButton.frame))
        for button in [pane.copyButton, pane.openButton] { _ = button.sendAction(button.action, to: button.target) }
        #expect(pasteboard.string(forType: .string) == sql && opened == [sql])
        pane.go(to: 1)
        pane.layoutSubtreeIfNeeded()
        #expect(pane.copyButton.isHidden && !pane.detailText.string.contains("Advice"))
        let lines = PlanLine.lines(of: Self.plan, advice: [2: PlanAdvice(reason: "Why.", sql: sql)])
        #expect(lines[0].lines[0].lines[1].lines.first?.content == .detail(.init("Advice", "Why. \(sql)")))
    }

    @Test func adviceWithoutAStatementHasNoButtons() {
        let pane = pane()
        pane.show(Self.plan, advice: [2: PlanAdvice(reason: "Use exists.")])
        pane.go(to: 2)
        pane.layoutSubtreeIfNeeded()
        #expect(pane.detailText.string.hasPrefix("Advice\nUse exists.\nSeq Scan"))
        #expect(pane.copyButton.isHidden && pane.openButton.isHidden)
        #expect(pane.outline.lines[0].lines[0].lines[1].lines.first?.content == .detail(.init("Advice", "Use exists.")))
    }

    @Test func aSmallPlanIsFittedAndALargeOneStaysReadable() throws {
        #expect(pane(width: 1000).graphScroll.magnification < 1)
        let many = QueryPlan(steps: [.init(.other, name: "Append", ownCost: 1, steps: (0..<300).map {
            .init(.scan, name: "Seq Scan", table: "part_\($0)", ownCost: $0 == 250 ? 90 : 1)
        })])
        let large = pane(many)
        #expect(large.graphScroll.magnification >= 0.8)
        // It opens at the step that costs the most.
        let worst = try #require(large.graphView.graph.frames[251])
        #expect(large.graphScroll.contentView.bounds.intersects(worst))
    }

    private func event(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int = 1) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks,
            pressure: 1))
    }

    /// In a window that is never shown.
    private func window(_ pane: PlanPane) -> NSWindow {
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        return window
    }

    @Test(arguments: [1100, 1400, 1800] as [CGFloat]) func aDoubleClickFoldsTheStepUnderIt(width: CGFloat) async throws {
        let pane = pane(width: width), window = window(pane), view = pane.graphView
        for id in [0, 1, 3] {
            let frame = try #require(view.graph.frames[id])
            let point = view.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            for clicks in 1...2 {
                // Another view may wait for the button to be let go, forever.
                try #require(window.contentView?.hitTest(point) === view)
                view.mouseDown(with: try event(.leftMouseDown, at: point, clicks: clicks))
            }
            #expect(view.graph.folded == [id] && view.selected == id)
            await pane.opening?.value
            #expect(pane.detailText.string.contains(view.graph.nodes[id].step.name))
            view.toggle(id)
            view.select(nil)
            pane.layoutSubtreeIfNeeded()
        }
    }

    @Test func adviceThatComesLaterMovesNothing() {
        let pane = pane()
        pane.graphView.toggle(3)
        pane.go(to: 2)
        pane.layoutSubtreeIfNeeded()
        let frames = pane.graphView.graph.frames
        pane.add([2: PlanAdvice(reason: "Why.", sql: "create index")])
        pane.layoutSubtreeIfNeeded()
        #expect(pane.graphView.graph.frames == frames && pane.graphView.selected == 2 && pane.graphView.graph.folded == [3])
        #expect(pane.detailText.string.hasPrefix("Advice\nWhy.") && !pane.copyButton.isHidden)
        #expect(pane.outline.lines[0].lines[0].lines[1].lines.map(\.content) == [
            .detail(.init("Advice", "Why. create index")), .detail(.init("Filter", "(total > 100)")),
        ])
    }

    @Test func adviceThatComesWhileTheTreeShowsIsInTheGraphToo() {
        let pane = pane()
        pane.go(to: 2)
        func choose(_ mode: PlanPane.Mode) {
            pane.modeSwitch.selectedSegment = PlanPane.Mode.allCases.firstIndex(of: mode)!
            _ = pane.modeSwitch.sendAction(pane.modeSwitch.action, to: pane.modeSwitch.target)
            pane.layoutSubtreeIfNeeded()
        }
        choose(.tree)
        pane.add([2: PlanAdvice(reason: "Why.", sql: "create index")])
        pane.layoutSubtreeIfNeeded()
        #expect(pane.copyButton.isHidden)
        choose(.graph)
        #expect(!pane.copyButton.isHidden && pane.detailText.string.hasPrefix("Advice\nWhy."))
    }

    /// A part of the tag is above the step's box.
    @Test func aClickAnywhereOnTheAdviceTagPicksItsStep() throws {
        let pane = pane(), window = window(pane), view = pane.graphView
        #expect(view.adviceFrame(2) == nil)
        pane.show(Self.plan, advice: [2: PlanAdvice(reason: "Why.", sql: "create index")])
        pane.layoutSubtreeIfNeeded()
        let tag = try #require(view.adviceFrame(2)), box = try #require(view.graph.frames[2])
        #expect(tag.minY < box.minY)
        for y in stride(from: tag.minY + 1, to: tag.maxY, by: 2) {
            view.select(nil)
            let point = view.convert(NSPoint(x: tag.midX, y: y), to: nil)
            try #require(window.contentView?.hitTest(point) === view)
            view.mouseDown(with: try event(.leftMouseDown, at: point))
            view.mouseUp(with: try event(.leftMouseUp, at: point))
            #expect(view.selected == 2, "\(y - tag.minY)")
        }
    }

    /// The first click must not move the graph, or the second one lands on another step.
    @Test(arguments: [1100, 1400, 1800] as [CGFloat]) func aDoubleClickOnAStepWithNothingInsideFoldsNoOther(width: CGFloat) async throws {
        let pane = pane(QueryPlan(steps: [.init(.sort, name: "Sort", ownCost: 1, steps: [.init(.aggregate, name: "Aggregate", ownCost: 1, steps: [
            .init(.scan, name: "Seq Scan", table: "orders", ownCost: 8),
        ])])]), width: width)
        let window = window(pane), view = pane.graphView, frame = try #require(view.graph.frames[2])
        for x in [frame.midX, frame.maxX - 20] {
            let point = view.convert(NSPoint(x: x, y: frame.midY), to: nil)
            for clicks in 1...2 {
                try #require(window.contentView?.hitTest(point) === view)
                view.mouseDown(with: try event(.leftMouseDown, at: point, clicks: clicks))
            }
            #expect(view.graph.folded.isEmpty && view.selected == 2)
            await pane.opening?.value
            #expect(pane.detailText.string.contains("Seq Scan"))
            view.select(nil)
            pane.layoutSubtreeIfNeeded()
        }
    }

    @Test func aGraphWithAFoldedBranchStaysThereWhenThePaneIsResized() throws {
        let pane = pane(QueryPlan(steps: [.init(.other, name: "Append", ownCost: 1, steps: [
            .init(.other, name: "Upper", ownCost: 1, steps: scans(40, "a")),
            .init(.other, name: "Lower", ownCost: 1, steps: scans(39, "b") + [.init(.scan, name: "Seq Scan", table: "worst", ownCost: 90)]),
        ])]))
        let window = window(pane), view = pane.graphView, clip = pane.graphScroll.contentView
        view.scroll(.zero)
        let fold = try #require(view.foldFrame(1))
        view.scrollToVisible(fold)
        view.mouseDown(with: try event(.leftMouseDown, at: view.convert(NSPoint(x: fold.midX, y: fold.midY), to: nil)))
        #expect(view.graph.folded == [1] && view.selected == nil)
        let folded = clip.bounds.origin.y
        pane.setFrameSize(NSSize(width: pane.frame.width, height: pane.frame.height + 1))
        pane.layoutSubtreeIfNeeded()
        #expect(abs(clip.bounds.origin.y - folded) < 2)
        withExtendedLifetime(window) {}
    }

    private func scans(_ count: Int, _ name: String) -> [QueryPlan.Step] {
        (0..<count).map { .init(.scan, name: "Seq Scan", table: "\(name)_\($0)", ownCost: 1) }
    }

    /// The graph gets smaller, which moves it by itself.
    @Test(arguments: [12, 40]) func aFoldedStepStaysWhereItIs(count: Int) throws {
        let pane = pane(QueryPlan(steps: [.init(.other, name: "Append", ownCost: 1, steps: [
            .init(.other, name: "Upper", ownCost: 1, steps: scans(count, "a")), .init(.other, name: "Lower", ownCost: 1, steps: scans(count, "b")),
        ])]))
        let view = pane.graphView, lower = count + 2
        #expect(view.graph.nodes[lower].step.name == "Lower")
        for selected in [nil, lower + count] {
            view.select(selected)
            view.scrollToNode(lower)
            view.toggle(lower)
            #expect(view.visibleRect.contains(try #require(view.graph.frames[lower])))
            view.toggle(lower)
        }
    }

    @Test func aGraphMovedByHandStaysThereWhenThePaneIsResized() throws {
        let pane = pane(QueryPlan(steps: [.init(.other, name: "Append", ownCost: 1, steps: scans(99, "a") + [
            .init(.scan, name: "Seq Scan", table: "worst", ownCost: 90),
        ])]))
        let window = window(pane), view = pane.graphView, clip = pane.graphScroll.contentView
        defer { withExtendedLifetime(window) {} }
        let opened = clip.bounds.origin.y
        #expect(opened > 1000)
        view.mouseDown(with: try event(.leftMouseDown, at: view.convert(NSPoint(x: 2, y: view.visibleRect.midY), to: nil)))
        let start = view.convert(NSPoint(x: 2, y: view.visibleRect.midY), to: nil)
        view.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: start.x, y: start.y - 400)))
        let moved = clip.bounds.origin.y
        #expect(moved < opened - 300)
        pane.setFrameSize(NSSize(width: pane.frame.width, height: pane.frame.height + 1))
        pane.layoutSubtreeIfNeeded()
        #expect(abs(clip.bounds.origin.y - moved) < 2)
    }

    @Test func aFittedGraphIsFittedAgainForAnotherFont() throws {
        func enlarge(_ pane: PlanPane) {
            pane.apply(font: .systemFont(ofSize: 20), text: .white, background: .black, fill: .darkGray)
            pane.layoutSubtreeIfNeeded()
        }
        let small = pane(width: 1000), before = small.graphScroll.magnification
        enlarge(small)
        #expect(small.graphScroll.magnification < before)
        let large = pane(QueryPlan(steps: [.init(.other, name: "Append", ownCost: 1, steps: scans(99, "a") + [
            .init(.scan, name: "Seq Scan", table: "worst", ownCost: 90),
        ])]))
        enlarge(large)
        #expect(large.graphView.visibleRect.intersects(try #require(large.graphView.graph.frames[100])))
        // One that the user has zoomed keeps its zoom.
        let zoomed = pane(width: 1000)
        zoomed.graphView.onArrange?()
        enlarge(zoomed)
        #expect(zoomed.graphScroll.magnification == before)
    }

    @Test func voiceOverFindsAStepWhereItIsDrawn() throws {
        let pane = pane(QueryPlan(steps: [.init(.other, name: "Append", ownCost: 1, steps: scans(100, "a"))]))
        let window = window(pane), view = pane.graphView
        #expect(pane.graphScroll.magnification < 1)
        let children = try #require(view.accessibilityChildren() as? [NSAccessibilityElement])
        for origin in [0.0, 900] {
            view.scroll(NSPoint(x: 0, y: origin))
            for id in [0, 1, 50] {
                let drawn = window.convertToScreen(view.convert(try #require(view.graph.frames[id]), to: nil))
                #expect(children[id].accessibilityFrame() == drawn && drawn.width < view.graph.metrics.node.width)
            }
        }
    }

    /// The server gives the rows of one lookup, and no number of runs.
    @Test func theInnerTableOfAJoinShowsAllItsRows() {
        let inner = QueryPlan.Step(.indexLookup, name: "ref", table: "o", rowCount: 50, totalRows: 50_090)
        #expect(PlanText.flow(inner) == "~50,090 rows")
        #expect(PlanText.flow(.init(.scan, name: "x", rowCount: 5, timesRun: 10, totalRows: 50)) == "~5 rows × 10 runs")
    }

    @Test func theTreeGoesToACostlyStepToo() throws {
        let pane = pane()
        pane.modeSwitch.selectedSegment = 1
        pane.modeSwitch.sendAction(pane.modeSwitch.action, to: pane.modeSwitch.target)
        #expect(pane.graphScroll.isHidden && !pane.outline.scrollView.isHidden)
        pane.go(to: 2)
        let view = try #require(pane.outline.scrollView.documentView as? NSOutlineView)
        let line = try #require(view.item(atRow: view.selectedRow) as? PlanLine)
        #expect(line.content == .step(Self.plan.steps[0].steps[0].steps[0]))
    }

    @Test func voiceOverReadsEachStep() throws {
        let children = try #require(pane().graphView.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(children.count == 5)
        #expect(children[2].accessibilityLabel() == "Seq Scan, orders, 71% of the cost, ~48,000 rows")
    }
}
