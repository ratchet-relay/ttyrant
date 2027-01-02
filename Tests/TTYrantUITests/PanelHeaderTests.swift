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
}
