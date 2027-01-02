import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

/// A panel in the bottom dock has its title and the button that hides it on
/// its tab, and not in its header too.
@MainActor @Suite(.serialized) struct PanelHeaderTests {
    private typealias Controller = TerminalWindowController
    private let app = AppDelegate()

    @Test(arguments: [
        ("workspaces", "Workspaces", "New Workspace"), ("git", "Git", "Fetch and Refresh"), ("agents", "Agents", "New Agent"),
        ("connections", "Connections", "New Connection"), ("macros", "Macros", "New Macro"), ("agentDetail", "Agent", nil),
    ])
    func aTabbedPanelHasItsTitleOnce(panel: String, title: String, button: String?) async throws {
        let controller = Controller(app: app, docks: [.left: Dock()])
        defer { controller.window?.close() }
        let window = try #require(controller.window)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        controller.movePanel(panel, to: DockPlace(.bottom), at: 0)
        controller.togglePanel(panel, byClick: true)
        let view: NSView = controller.keyboardPanels[panel] ?? controller.agentDetailView
        #expect(view.window === window)
        window.layoutIfNeeded()

        await withAccessibility {
            @MainActor func has(_ words: String) -> Bool {
                RowElement(object: view).all.contains { $0.label == words || $0.value == words }
            }
            @MainActor func wait(_ condition: () -> Bool) async {
                await waitUntil(condition)
                #expect(condition())
            }
            if let button { await wait { has(button) } } else { await wait { has("No agent in this tab.") } }
            await wait { !has(title) && !has("Hide") }

            // In a side dock there is no tab to say it.
            controller.movePanel(panel, to: DockPlace(.left), at: 0)
            await wait { has(title) && has("Hide") }
            if let button { #expect(has(button)) }

            controller.movePanel(panel, to: DockPlace(.bottom), at: 0)
            await wait { !has(title) && !has("Hide") }
        }
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    /// The bottom dock's own button, the only one there that hides a panel.
    private func hideButton(_ window: NSWindow) throws -> NSButton {
        window.layoutIfNeeded()
        let content = try #require(window.contentView)
        return try #require(
            all(content).compactMap { $0 as? NSButton }
                .first { $0.toolTip == "Hide" && !$0.isHiddenOrHasHiddenAncestor })
    }

    /// Git too, which a click on its strip button gives the keyboard first.
    @Test(arguments: ["git", "agents"])
    func theDocksButtonHidesAPanelAtOnce(panel: String) throws {
        let controller = Controller(app: app, docks: [.left: Dock()])
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        controller.movePanel(panel, to: DockPlace(.bottom), at: 0)
        controller.togglePanel(panel, byClick: true)
        controller.focusActivePane()
        #expect(controller.layout.isShowing(panel) && controller.keyboardPanels[panel]?.hasKeyboard == false)
        let window = try #require(controller.window)
        let button = try hideButton(window)
        #expect(button.sendAction(button.action, to: button.target))
        #expect(!controller.layout.isShowing(panel))
    }

    @Test func tabsLeaveRoomForTheHideButtonInANarrowDock() throws {
        let controller = Controller(app: app, docks: [.left: Dock(length: 300), .right: Dock(length: 320)])
        defer { controller.window?.close() }
        let window = try #require(controller.window)
        controller.movePanel(Controller.workspacesPanel, to: DockPlace(.left), at: 0)
        controller.movePanel(Controller.agentDetailPanel, to: DockPlace(.right), at: 0)
        controller.togglePanel(Controller.workspacesPanel, byClick: true)
        controller.togglePanel(Controller.agentDetailPanel, byClick: true)
        let panels = [Controller.gitPanel, Controller.agentsPanel, Controller.connectionsPanel, Controller.macrosPanel]
        for (index, panel) in panels.enumerated() { controller.movePanel(panel, to: DockPlace(.bottom), at: index) }
        for panel in panels {
            controller.togglePanel(panel, byClick: true)
            let button = try hideButton(window)
            let bar = try #require(button.superview)
            #expect(bar.bounds.width < 250, "the dock is not narrow: \(bar.bounds.width)")
            let tabs = bar.subviews.filter { $0.accessibilityRole() == .radioButton }.sorted { $0.frame.minX < $1.frame.minX }
            #expect(tabs.count == 4)
            #expect(tabs.allSatisfy { $0.frame.width > 10 && $0.frame.maxX <= button.frame.minX })
            #expect(zip(tabs, tabs.dropFirst()).allSatisfy { $0.frame.maxX <= $1.frame.minX })
            // The one on show has its whole title.
            let selected = try #require(tabs.first { $0.accessibilityValue() as? Bool == true })
            let label = try #require(selected.subviews.first as? NSTextField)
            #expect(label.frame.width >= label.intrinsicContentSize.width && label.lineBreakMode == .byClipping)
            #expect(selected.bounds.contains(label.frame))
        }
    }
}
