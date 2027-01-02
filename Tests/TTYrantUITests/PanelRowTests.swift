import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// An element as VoiceOver has it.
@MainActor struct RowElement {
    let object: NSObject

    private func read(_ name: String, as key: String? = nil) -> Any? {
        object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: key ?? name) : nil
    }
    var role: String { read("accessibilityRole") as? String ?? "" }
    /// A plain text has its words as its value.
    var label: String { read("accessibilityLabel") as? String ?? "" }
    var value: String { read("accessibilityValue") as? String ?? "" }
    var isSelected: Bool { read("isAccessibilitySelected", as: "accessibilitySelected") as? Bool ?? false }
    var children: [RowElement] { (read("accessibilityChildren") as? [NSObject] ?? []).map(RowElement.init) }
    var all: [RowElement] { [self] + children.flatMap(\.all) }
    private var actions: [NSAccessibilityCustomAction] {
        read("accessibilityCustomActions") as? [NSAccessibilityCustomAction] ?? []
    }
    var actionNames: [String] { actions.map(\.name) }

    func press() -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard object.responds(to: selector) else { return false }
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(object.method(for: selector), to: Press.self)(object, selector)
    }

    /// Does one of the actions VoiceOver lists.
    func act(_ name: String) -> Bool {
        guard let action = actions.first(where: { $0.name == name }) else { return false }
        if let handler = action.handler { return handler() }
        guard let target = action.target as? NSObject, let selector = action.selector else { return false }
        _ = target.perform(selector, with: action)
        return true
    }
}

/// The first element whose label is `label`, or has it as one of its parts.
@MainActor func accessibilityElement(labeled label: String, in view: NSView) -> RowElement? {
    RowElement(object: view).all.first { $0.label == label || $0.label.components(separatedBy: ", ").contains(label) }
}

/// What the rows of the panels do with the keyboard, and what VoiceOver has of them.
@MainActor @Suite(.serialized) struct PanelRowTests {
    private func show(_ view: NSView, height: CGFloat = 500) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func wait(sourceLocation: SourceLocation = #_sourceLocation, for condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: sourceLocation)
    }

    private func key(_ code: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0, windowNumber: 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }

    /// The list's scroll view: the one with the most in it.
    private func scroller(in view: NSView) -> NSScrollView? {
        func all(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(all) }
        return all(view).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    private func gitStatus(_ paths: [String], staged: Set<String> = []) -> GitStatus {
        var status = GitStatus(root: "/repo", porcelain: Data())
        status.files = paths.map { path in
            var file = GitFile(path: path)
            if staged.contains(path) { file.staged = .modified } else { file.unstaged = .modified }
            return file
        }
        return status
    }

    // MARK: Workspaces

    private func workspaces() -> (model: WorkspacesPanelModel, here: WorkspaceID, there: WorkspaceID) {
        let model = WorkspacesPanelModel()
        let (here, there) = (WorkspaceID(), WorkspaceID())
        model.items = [
            .init(id: here, title: "Here", tabs: [
                .init(id: TabID(), title: "zsh", kind: .terminal, isSelected: true),
                .init(id: TabID(), title: "vim", kind: .terminal, attention: .blocked, isSelected: false),
            ]),
            .init(id: there, title: "There", tabs: [.init(id: TabID(), title: "top", kind: .terminal, isSelected: true)]),
        ]
        model.selected = here
        model.onSetCollapsed = { [weak model] id, folds in
            guard let model, let at = model.items.firstIndex(where: { $0.id == id }) else { return }
            model.items[at].isCollapsed = folds
        }
        return (model, here, there)
    }

    @Test func aPressShowsAWorkspaceOrATab() async throws {
        let (model, _, there) = workspaces()
        var shown: [WorkspaceID] = [], tabs: [TabID] = []
        model.onSelect = { shown.append($0) }
        model.onSelectTab = { tabs.append($0) }
        let view = WorkspacesPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            @MainActor func row(_ label: String) -> RowElement? { accessibilityElement(labeled: label, in: view) }
            await wait { row("There") != nil }
            #expect(row("There")?.press() == true)
            // Shown, not folded.
            #expect(shown == [there] && !model.items[1].isCollapsed)
            #expect(row("There")?.act("Hide Tabs") == true && model.items[1].isCollapsed)
            // The one on show folds, as with a click.
            #expect(row("Here")?.isSelected == true && row("Here")?.press() == true)
            #expect(shown == [there] && model.items[0].isCollapsed)
            model.items[0].isCollapsed = false
            await wait { row("zsh")?.isSelected == true && row("vim")?.isSelected == false }
            #expect(row("vim")?.label.contains("An agent here needs you") == true)
            #expect(row("vim")?.role == "AXButton" && row("vim")?.press() == true)
            #expect(tabs == [model.items[0].tabs[1].id])
        }
    }

    @Test func leftAndRightFoldTheWorkspaceOnShow() throws {
        let (model, _, _) = workspaces()
        let view = WorkspacesPanelView.hosted(model)
        #expect(view.handle(try key(123)) && model.items.map(\.isCollapsed) == [true, false])
        #expect(view.handle(try key(123)) && model.items.map(\.isCollapsed) == [true, false])
        #expect(view.handle(try key(124)) && model.items.map(\.isCollapsed) == [false, false])
    }

    @Test func theTabOnShowIsScrolledTo() async throws {
        let (model, _, _) = workspaces()
        model.items[0].tabs = (0..<60).map { .init(id: TabID(), title: "t\($0)", kind: .terminal, isSelected: $0 == 0) }
        let view = WorkspacesPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await wait { (scroller(in: view)?.documentView?.frame.height ?? 0) > 1000 }
        model.items[0].tabs[0].isSelected = false
        model.items[0].tabs[50].isSelected = true
        await wait { (scroller(in: view)?.contentView.bounds.minY ?? 0) > 500 }
    }

    @Test func aRenameLeftForAnotherPlaceSaysSo() {
        let (model, here, _) = workspaces()
        var ends: [Bool] = [], names: [String] = []
        model.onEndEditing = { ends.append($0) }
        model.onRename = { names.append($1) }
        model.editing = here
        model.finishEditing(here, title: "One", isLeaving: true)
        // The field goes, which is no second end.
        model.finishEditing(here, title: "One", isLeaving: true)
        model.editing = here
        model.finishEditing(here, title: "Two")
        #expect(ends == [true, false] && names == ["One", "Two"])
    }

    /// In a real window: the panel the user went to keeps the keyboard, and
    /// Return gives it to the pane.
    @Test func aRenameLeavesTheKeyboardWhereTheUserWent() async throws {
        typealias Controller = TerminalWindowController
        let controller = Controller(app: AppDelegate(), docks: [.left: Dock()])
        controller.newTab(directory: nil)
        controller.movePanel(Controller.macrosPanel, to: DockPlace(.left, .lower), at: 0)
        controller.movePanel(Controller.workspacesPanel, to: DockPlace(.left), at: 0)
        controller.togglePanel(Controller.macrosPanel, byClick: true)
        let window = try #require(controller.window)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        defer { window.close() }
        let workspaces = try #require(controller.keyboardPanels[Controller.workspacesPanel])
        let macros = try #require(controller.keyboardPanels[Controller.macrosPanel])

        controller.togglePanel(Controller.workspacesPanel, byClick: true)
        // Drawn, as it is before anybody can rename in it.
        window.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        controller.beginRenamingWorkspace()
        await wait { workspaces.hasKeyboard }
        macros.takeKeyboard()
        // Long enough for what the end of the rename puts off.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(macros.hasKeyboard && !workspaces.hasKeyboard)

        controller.beginRenamingWorkspace()
        await wait { workspaces.hasKeyboard }
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        await wait { controller.paneWithKeyboard != nil }
    }

    // MARK: Git

    @Test func aFileIsOneElementBesideItsButton() async throws {
        let model = GitPanelModel()
        var status = gitStatus(["a.txt", "b.txt"])
        var (main, other) = (GitWorktree(path: "/repo"), GitWorktree(path: "/repo-x"))
        (main.branch, other.branch) = ("main", "feature")
        status.worktrees = [main, other]
        model.status = status
        var done: [String] = []
        model.onShowDiff = { file, _, _ in done.append("diff \(file.path)") }
        model.onStage = { done.append("stage \($0.map(\.path))") }
        model.onDiscard = { done.append("discard \($0.map(\.path))") }
        model.onOpenWorktree = { done.append("open \($0)") }
        let view = GitPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            @MainActor func row(_ label: String) -> RowElement? { accessibilityElement(labeled: label, in: view) }
            await wait { row("Modified")?.label == "Modified, a.txt" }
            #expect(row("Modified")?.press() == true)
            await wait { row("Modified")?.isSelected == true }
            #expect(row("Modified")?.act("Discard Changes…") == true)
            #expect(row("Stage")?.label == "Stage, a.txt" && row("Stage")?.press() == true)
            #expect(row("feature")?.press() == true)
            #expect(done == ["diff a.txt", "discard [\"a.txt\"]", "stage [\"a.txt\"]", "open /repo-x"])
        }
    }

    @Test func theKeyboardGoesOnFromAFileThatIsStaged() {
        let paths = ["a", "b", "c", "d"]
        func model(on path: String) -> GitPanelModel {
            let model = GitPanelModel()
            model.status = gitStatus(paths)
            _ = model.click(GitRow(path: path, staged: false), command: false, shift: false)
            return model
        }
        func next(_ key: GitPanelModel.Key, from path: String, staged: Set<String>) -> String? {
            let model = model(on: path)
            model.status = gitStatus(paths, staged: staged)
            // A second look at the repository changes nothing.
            model.status = gitStatus(paths, staged: staged)
            _ = model.press(key)
            return model.cursor.map { ($0.staged ? "staged " : "") + $0.path }
        }
        #expect(next(.down, from: "b", staged: ["b"]) == "c")
        #expect(next(.up, from: "b", staged: ["b"]) == "a")
        #expect(next(.down, from: "b", staged: ["b", "c"]) == "d")
        // The last one: back to what is left above.
        #expect(next(.down, from: "d", staged: ["d"]) == "c")
        // Nothing left on its side.
        #expect(next(.down, from: "b", staged: Set(paths)) == "staged a")
        // Another repository.
        let model = model(on: "b")
        model.status = gitStatus(["x", "y"])
        _ = model.press(.down)
        #expect(model.cursor?.path == "x")
    }

    @Test func theFileTheKeyboardIsOnIsScrolledTo() async throws {
        let model = GitPanelModel()
        model.status = gitStatus((10..<70).map { "f\($0)" })
        let view = GitPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await wait { (scroller(in: view)?.documentView?.frame.height ?? 0) > 1000 }
        for _ in 0..<50 { _ = model.press(.down) }
        await wait { (scroller(in: view)?.contentView.bounds.minY ?? 0) > 500 }
    }

    // MARK: Agents

    private func agents(_ panes: [String]) -> AgentsPanelModel {
        let store = AgentStore()
        for pane in panes { store.apply(AgentEvent(paneID: pane, name: "SessionStart")) }
        store.groupsByWorkspace = true
        let model = AgentsPanelModel(store: store)
        model.activePane = panes[0]
        return model
    }

    @Test func anAgentIsOneElementThatGoesToItsPane() async throws {
        let model = agents(["one", "two"])
        var shown: [String] = []
        model.onSelect = { shown.append($0) }
        let view = AgentsPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            @MainActor func rows() -> [RowElement] {
                RowElement(object: view).all.filter { $0.role == "AXButton" && $0.label.contains("Idle") }
            }
            await wait { rows().count == 2 }
            #expect(rows().map(\.isSelected) == [true, false])
            #expect(rows().last?.press() == true && shown == ["two"])
        }
    }

    @Test func leftAndRightFoldTheActiveAgentsWorkspace() throws {
        let model = agents(["one"])
        let view = AgentsPanelView.hosted(model)
        #expect(view.handle(try key(123)) && model.store.isFolded(nil))
        #expect(view.handle(try key(123)) && model.store.isFolded(nil))
        #expect(view.handle(try key(124)) && !model.store.isFolded(nil))
        // Nothing to fold in the plain list.
        model.store.groupsByWorkspace = false
        #expect(view.handle(try key(123)) && !model.store.isFolded(nil))
    }

    @Test func theActiveAgentIsScrolledTo() async throws {
        let model = agents((0..<30).map { "p\($0)" })
        let view = AgentsPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await wait { (scroller(in: view)?.documentView?.frame.height ?? 0) > 1000 }
        model.activePane = "p25"
        await wait { (scroller(in: view)?.contentView.bounds.minY ?? 0) > 500 }
    }

    /// The answers to a call it asks to make stay buttons, beside its row.
    @Test func anAgentThatAsksKeepsItsAnswers() async throws {
        let model = agents(["one"])
        var asked = try #require(AgentEvent(paneID: "one", payload: Data(
            #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","session_id":"s","tool_input":{"command":"make"}}"#.utf8)))
        asked.requestID = "r"
        model.store.apply(asked)
        var shown: [String] = []
        model.onSelect = { shown.append($0) }
        let view = AgentsPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            @MainActor func row(_ label: String) -> RowElement? { accessibilityElement(labeled: label, in: view) }
            await wait { row("Allow")?.role == "AXButton" && row("Deny")?.role == "AXButton" }
            #expect(row("Needs permission")?.press() == true && shown == ["one"])
            #expect(model.store.roster["one"]?.approvals.count == 1)
        }
    }

    /// A row has one line for the call: it offers no Allow for what is not on it.
    @Test(arguments: ["echo ok\ntouch hidden", "echo " + String(repeating: "word ", count: 30) + "; touch hidden"])
    func aCallThatARowCannotShowWholeIsNotAllowedThere(command: String) async throws {
        let model = agents(["one"])
        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "tool_name": "Bash", "session_id": "s", "tool_input": ["command": command],
        ])
        var asked = try #require(AgentEvent(paneID: "one", payload: payload))
        asked.requestID = "r"
        model.store.apply(asked)
        var shown: [String] = []
        model.onSelect = { shown.append($0) }
        let view = AgentsPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            @MainActor func row(_ label: String) -> RowElement? { accessibilityElement(labeled: label, in: view) }
            await wait { row("Show All")?.role == "AXButton" && row("Deny")?.role == "AXButton" }
            #expect(row("Allow") == nil)
            #expect(row("Show All")?.press() == true && shown == ["one"])
        }

        // The agent's detail shows all of it, with the answers below.
        let detail = AgentDetailView.hosted(model)
        let detailWindow = show(detail)
        defer { detailWindow.close() }
        await withAccessibility {
            await wait { accessibilityElement(labeled: "Allow", in: detail)?.role == "AXButton" }
        }
    }

    // MARK: From the shortcut to the keys

    /// As a user does it, with one panel on show: its shortcut, then the arrows,
    /// as key events of a window of the app.
    @Test func theArrowsWorkAfterThePanelsShortcut() async throws {
        typealias Controller = TerminalWindowController
        let app = AppDelegate()
        app.perform(.newWindow)
        let controller = try #require(app.allWindows(first: Controller(app: app)).last)
        let window = try #require(controller.window)
        defer { window.close() }
        controller.newTab(directory: nil)
        controller.newTab(directory: nil)
        for edge in DockEdge.allCases {
            for slot in [DockSlot.upper, .lower] {
                if let shown = controller.layout.shownPanels[DockPlace(edge, slot)] { controller.hidePanel(shown) }
            }
        }
        app.agents.groupsByWorkspace = true
        let tabs = controller.layout.listedTabs
        let workspace = controller.layout.selectedWorkspace
        @MainActor func press(_ code: UInt16) async throws {
            // No Claude runs there, so the app soon takes them for gone.
            for pane in controller.layout.panes {
                app.agents.apply(AgentEvent(paneID: pane.rawValue.uuidString, name: "SessionStart"))
            }
            window.sendEvent(try key(code))
            // What takes the keyboard a turn later would show here.
            try await Task.sleep(for: .milliseconds(100))
        }
        for panel in [Controller.workspacesPanel, Controller.agentsPanel] {
            let view = try #require(controller.keyboardPanels[panel])
            @MainActor func isFolded() -> Bool {
                panel == Controller.agentsPanel
                    ? app.agents.isFolded(workspace) : controller.layout.workspace(workspace)?.isCollapsed == true
            }
            controller.togglePanel(panel)
            try #require(view.hasKeyboard)
            let start = try #require(controller.layout.selectedTab)
            try await press(126)
            #expect(controller.layout.selectedTab == tabs[1] && view.hasKeyboard)
            try await press(125)
            #expect(controller.layout.selectedTab == start && view.hasKeyboard)
            try await press(123)
            #expect(isFolded() && view.hasKeyboard)
            try await press(124)
            #expect(!isFolded() && view.hasKeyboard)
            try await press(53)
            #expect(controller.paneWithKeyboard != nil)
            controller.hidePanel(panel)
        }
    }

    // MARK: Turns

    @Test func aTurnIsReviewedByAPress() async throws {
        let store = AgentStore()
        store.apply(AgentEvent(paneID: "one", name: "SessionStart"))
        var asked = AgentEvent(paneID: "one", name: "UserPromptSubmit")
        asked.prompt = "Fix the thing"
        store.apply(asked)
        store.apply(AgentEvent(paneID: "one", name: "Stop"))
        let model = AgentsPanelModel(store: store)
        model.activePane = "one"
        var reviewed = 0
        model.onReview = { _, _, _ in reviewed += 1 }
        let view = AgentDetailView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            @MainActor func prompt() -> RowElement? {
                RowElement(object: view).all.first { ($0.label + $0.value).contains("Fix the thing") }
            }
            await wait { prompt()?.role == "AXButton" }
            #expect(prompt()?.press() == true && reviewed == 1)
        }
    }
}
