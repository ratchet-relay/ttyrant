import AppKit
import Foundation
import Testing

@testable import TTYrantKit
@testable import TTYrantUI

@MainActor
struct TaskManagerTests {
    private static let app: pid_t = 10

    private func process(
        _ pid: pid_t, under parent: pid_t, _ name: String, session: String? = nil, pane: String? = nil,
        bundle: String = "com.ttyrant.TTYrant", cpu: Double = 0, memory: UInt64 = 1 << 20
    ) -> RunningProcess {
        var made = RunningProcess(
            id: ProcessIdentity(pid: pid, seconds: UInt64(Date().timeIntervalSince1970) - UInt64(pid) * 60), parent: parent, name: name,
            origin: session == nil && pane == nil ? nil : ProcessOrigin(sessionID: session, paneID: pane, bundleID: bundle, root: "/ours"),
            cpu: cpu, memory: memory)
        made.script = name == "node" ? "server.js" : nil
        made.isDockerMachine = name.hasPrefix("com.apple.Virtualization")
        return made
    }

    private let terminals = [
        ListedTerminal(terminal: ProcessTerminal(paneID: "B", shell: 40), title: "npm · ~/web"),
        ListedTerminal(terminal: ProcessTerminal(paneID: "C", shell: 45), title: "~/notes"),
        ListedTerminal(terminal: ProcessTerminal(paneID: "A", shell: 20, sessionID: "now"), title: "Fix the login"),
    ]

    private var processes: [RunningProcess] {
        [
            process(Self.app, under: 1, "TTYrant"), process(40, under: Self.app, "zsh"),
            process(45, under: Self.app, "zsh"),
            process(41, under: 40, "node", pane: "B", cpu: 180, memory: 700 << 20),
            process(20, under: Self.app, "zsh"), process(21, under: 20, "claude", pane: "A", cpu: 4, memory: 320 << 20),
            process(22, under: 21, "swift-build", session: "now", pane: "A", cpu: 95.5, memory: 210 << 20),
            process(30, under: 1, "mysqld", session: "0123456789", pane: "A", cpu: 1, memory: 400 << 20),
            process(50, under: 1, "com.docker.backend", session: "now", pane: "A", bundle: "com.docker.docker"),
            process(60, under: 1, "com.apple.Virtualization.VirtualMachine", cpu: 231, memory: 14 << 30),
        ]
    }

    private func made(names: [String: String] = [:], onReveal: @escaping (String) -> Void = { _ in }) -> TaskManagerWindowController {
        let model = TaskManagerModel(terminals: { [] }, sessionName: { names[$0] })
        let controller = TaskManagerWindowController(model: model, appearance: AppearanceStore(), onReveal: onReveal)
        controller.outline.sortDescriptors = []
        model.show(processes, terminals, app: Self.app, root: "/ours")
        controller.reload()
        return controller
    }

    private func select(_ pid: pid_t, in controller: TaskManagerWindowController) throws {
        controller.outline.expandItem(nil, expandChildren: true)
        let row = try #require((0..<controller.outline.numberOfRows).first {
            (controller.outline.item(atRow: $0) as? ProcessRow)?.process?.pid == pid
        })
        controller.outline.selectRowIndexes([row], byExtendingSelection: false)
    }

    private var picked: (TaskManagerWindowController) -> pid_t? {
        { ($0.outline.item(atRow: $0.outline.selectedRow) as? ProcessRow)?.process?.pid }
    }

    @Test func sessionsComeFirstAndWhatIsLeftHasItsSessionsName() {
        let rows = made().rows
        #expect(rows.map { TaskManagerWindowController.text($0, .name) } == [
            "Claude: Fix the login", "Terminal: npm · ~/web", "Left running: Session 01234567", "App: Docker", "Idle terminals",
        ])
        #expect(rows.map(\.note) == [
            "", "", "Its Claude session ended, this did not", "Opened by Claude in “Fix the login”",
            "Only a shell, waiting for a command",
        ])
        #expect(rows.allSatisfy { $0.icon != nil })
        func inside(_ row: ProcessRow) -> [String] { row.children.flatMap { [TaskManagerWindowController.text($0, .name)] + inside($0) } }
        #expect(inside(rows[0]) == ["Shell: zsh", "Claude Code", "Command: swift-build"])
        #expect(inside(rows[1]) == ["Shell: zsh", "Command: node server.js"])
        #expect(inside(rows[3]) == ["Process: com.docker.backend", "Virtual machine: all containers"])
        #expect(inside(rows[4]) == ["Shell: ~/notes"])
    }

    @Test func everyRowOfAnOpenTerminalGoesToIt() throws {
        var shown: [String] = []
        let controller = made { shown.append($0) }
        // A session, a busy shell, an idle one; then what is in no terminal.
        for pid: pid_t in [22, 41, 45, 30, 60] {
            try select(pid, in: controller)
            controller.revealPicked()
        }
        #expect(shown == ["A", "B", "C"])
    }

    @Test func onlyTheFirstColumnHasIcons() throws {
        let controller = made()
        for (place, column) in controller.outline.tableColumns.enumerated() {
            let cell = try #require(controller.outlineView(controller.outline, viewFor: column, item: controller.rows[0]) as? NSTableCellView)
            #expect((cell.imageView?.image != nil) == (place == 0))
        }
    }

    @Test func openingAGroupShowsAllInItButWhatTheUserFolded() throws {
        let controller = made()
        let outline = controller.outline
        let group = controller.rows[0]
        outline.toggle(group)
        let shell = group.children[0], claude = shell.children[0]
        #expect(outline.isItemExpanded(shell) && outline.isItemExpanded(claude))
        outline.toggle(claude)
        controller.reload()
        #expect(!outline.isItemExpanded(claude))
        outline.toggle(group)
        outline.toggle(group)
        #expect(outline.isItemExpanded(shell) && !outline.isItemExpanded(claude))
    }

    @Test func aRowOpensWhenItGetsItsFirstChild() {
        let controller = made()
        func show(_ found: [RunningProcess]) {
            controller.model.show(found, terminals, app: Self.app, root: "/ours")
            controller.reload()
        }
        show(processes.filter { $0.pid != 22 })
        controller.outline.toggle(controller.rows[0])
        show(processes)
        #expect(controller.outline.isItemExpanded(controller.rows[0].children[0].children[0]))
    }

    @Test func openingARowIsDoneAtOnce() {
        let controller = made()
        let outline = controller.outline
        let before = outline.numberOfRows
        outline.toggle(controller.rows[0])
        #expect(outline.isItemExpanded(controller.rows[0]) && outline.numberOfRows > before)
        outline.toggle(controller.rows[0])
        #expect(outline.numberOfRows == before)
    }

    @Test func everyColumnFitsAtFirst() throws {
        let controller = made()
        controller.outline.expandItem(nil, expandChildren: true)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let last = controller.outline.rect(ofColumn: controller.outline.numberOfColumns - 1)
        #expect(last.maxX <= controller.outline.visibleRect.maxX)
    }

    @Test func aHeaderSortsTheGroupsAndWhatIsInThem() {
        let controller = made()
        controller.outline.sortDescriptors = [NSSortDescriptor(key: "cpu", ascending: false)]
        #expect(controller.rows.map(\.name).prefix(3) == ["Docker", "npm · ~/web", "Fix the login"])
        controller.outline.sortDescriptors = [NSSortDescriptor(key: "memory", ascending: false)]
        #expect(controller.rows.map(\.name).prefix(2) == ["Docker", "npm · ~/web"])
    }

    @Test func whatIsSelectedAndOpenStaysThroughAnUpdate() throws {
        let controller = made()
        try select(22, in: controller)
        controller.model.show(processes.filter { $0.pid != 40 && $0.pid != 41 }, terminals, app: Self.app, root: "/ours")
        controller.reload()
        #expect(picked(controller) == 22)
    }

    @Test func onlyWhatWasPickedIsStoppedAndOnlyOnceAgreed() throws {
        let controller = made()
        var stopped: [([pid_t], Bool)] = []
        controller.stop = { stopped.append(($0.map(\.pid), $1)) }
        var asked: [String] = []
        controller.confirm = { message, _, _ in asked.append(message); return false }
        try select(21, in: controller)
        #expect(controller.askToStop(force: false) && stopped.isEmpty)
        controller.confirm = { message, _, _ in asked.append(message); return true }
        controller.askToStop(force: true)
        #expect(asked == ["Stop “claude” (21)?", "Force Stop “claude” (21)?"])
        #expect(stopped.count == 1 && stopped.first?.0 == [21] && stopped.first?.1 == true)
    }

    @Test func aWholeGroupIsStoppedOnlyWhenItWasLeftRunning() {
        let controller = made()
        var stopped: [pid_t] = []
        controller.stop = { found, _ in stopped = found.map(\.pid) }
        controller.confirm = { _, _, _ in true }
        controller.outline.selectRowIndexes([0], byExtendingSelection: false)
        #expect(!controller.askToStop(force: false) && stopped.isEmpty)
        controller.outline.selectRowIndexes([2], byExtendingSelection: false)
        #expect(controller.askToStop(force: false) && stopped == [30])
    }

    @Test func dockersMachineCannotBeStopped() throws {
        let controller = made()
        controller.stop = { _, _ in Issue.record("It was stopped") }
        controller.confirm = { _, _, _ in true }
        try select(60, in: controller)
        #expect(!controller.askToStop(force: true))
        controller.outline.selectRowIndexes([controller.outline.row(forItem: controller.rows[3])], byExtendingSelection: false)
        #expect(!controller.askToStop(force: true))
    }

    @Test func aRealProcessEndsAndAReusedNumberIsLeftAlone() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        // Far longer than the test: a full run can hold it up for a minute.
        child.arguments = ["3600"]
        try child.run()
        defer { child.terminate() }
        let id = try #require(ProcessIdentity(child.processIdentifier))
        TaskManagerModel.stop([ProcessIdentity(pid: id.pid, seconds: 1)], force: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(child.isRunning)
        TaskManagerModel.stop([id], force: false)
        for _ in 0..<40 where child.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!child.isRunning)
    }

    @Test func itReadsOnlyWhileItIsWatched() async throws {
        var reads = 0
        let model = TaskManagerModel(terminals: { reads += 1; return [] }, sessionName: { _ in nil })
        #expect(!model.isWatching && reads == 0)
        model.watch(true)
        for _ in 0..<60 where reads < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(reads >= 2)
        model.watch(false)
        try await Task.sleep(for: .milliseconds(100))
        let after = reads
        try await Task.sleep(for: .milliseconds(700))
        #expect(reads == after && !model.isWatching)
    }

    @Test func endedSessionsGetTheirSavedNames() async {
        let controller = made(names: ["0123456789": "SQL Server driver"])
        #expect(controller.rows[2].name == "Session 01234567")
        await controller.model.findNames()
        controller.reload()
        #expect(controller.rows[2].name == "SQL Server driver")
        #expect(controller.model.sessionID(of: controller.rows[2].owner) == "0123456789")
    }

    @Test func aNewNameShowsWithoutAnotherPrompt() async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: transcript) }
        func title(_ name: String) -> Data { Data((#"{"type":"custom-title","customTitle":"\#(name)","sessionId":"s"}"# + "\n").utf8) }
        try title("Old name").write(to: transcript)
        let store = AgentStore()
        func tell(_ hook: String) throws {
            let json = #"{"hook_event_name":"\#(hook)","session_id":"s","transcript_path":"\#(transcript.path)"}"#
            store.apply(try #require(AgentEvent(paneID: "A", payload: Data(json.utf8))))
        }
        func waitFor(_ name: String) async throws {
            for _ in 0..<200 where store.roster["A"]?.title != name { try await Task.sleep(for: .milliseconds(20)) }
        }
        try tell("SessionStart")
        try tell("Stop")
        try await waitFor("Old name")
        #expect(store.roster["A"]?.title == "Old name")
        let file = try FileHandle(forWritingTo: transcript)
        try file.seekToEnd()
        try file.write(contentsOf: title("New name"))
        try file.close()
        store.lookForNewNames()
        try await waitFor("New name")
        #expect(store.roster["A"]?.title == "New name")
    }

    @Test func timesAndNumbersAreShort() {
        #expect(TaskManagerWindowController.elapsed(5) == "5s")
        #expect(TaskManagerWindowController.elapsed(125) == "2m 5s")
        #expect(TaskManagerWindowController.elapsed(3 * 3600 + 60) == "3h 1m")
        #expect(TaskManagerWindowController.elapsed(90000) == "1d 1h")
    }

    /// Run by hand: what the window costs with this Mac's own processes, all of them listed.
    @Test func whatItCosts() async throws {
        guard ProcessInfo.processInfo.environment["TASK_MANAGER_COST"] != nil else { return }
        let all = ProcessSampler().sample()
        let listed = all.filter { $0.parent == 1 }.map {
            ListedTerminal(terminal: ProcessTerminal(paneID: "\($0.pid)", shell: $0.pid), title: $0.name)
        }
        let model = TaskManagerModel(terminals: { listed }, sessionName: { _ in nil })
        let controller = TaskManagerWindowController(model: model, appearance: AppearanceStore(), onReveal: { _ in })
        await model.refresh()
        controller.outline.expandItem(nil, expandChildren: true)
        func used() -> Double { Double(clock()) / Double(CLOCKS_PER_SEC) }
        let before = used()
        let times = 10
        for _ in 0..<times {
            await model.refresh()
            controller.window?.contentView?.layoutSubtreeIfNeeded()
        }
        let each = (used() - before) / Double(times)
        for machine in all where machine.isDockerMachine { print("VM \(machine.pid) \(machine.name) \(machine.memory >> 20) MB") }
        print("COST rows \(controller.outline.numberOfRows), \(each * 1000) ms of CPU an update, \(each / 2 * 100)% of a core")
    }

    @Test func aPictureOfIt() throws {
        guard let folder = ProcessInfo.processInfo.environment["TASK_MANAGER_PICTURE"] else { return }
        let controller = made()
        try select(22, in: controller)
        let view = try #require(controller.window?.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        // The window's background is not the view's to draw.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        controller.window?.backgroundColor.setFill()
        view.bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/task-manager.png"))
    }
}
