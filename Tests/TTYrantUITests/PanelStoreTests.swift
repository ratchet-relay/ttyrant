import AppKit
import Observation
import Testing

@testable import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct PanelStoreTests {
    @Observable
    final class FakePlugin {
        var isOn = true
    }

    private func makeApp() -> (AppDelegate, TerminalWindowController) {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        let controller = TerminalWindowController(app: app, docks: [:])
        controller.confirm = { _, _, _ in true }
        controller.newTab(directory: nil)
        app.panels.onChange = { [weak controller] in controller?.panelsChanged() }
        controller.window?.layoutIfNeeded()
        return (app, controller)
    }

    /// The panel buttons in the window's strips, by title.
    private func buttons(in controller: TerminalWindowController) -> Set<String> {
        func all(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
        let titles = Set(PanelStore.builtIn.map(\.title))
        let labels = all(controller.window!.contentView!)
            .filter { $0.accessibilityRole() == .button }.compactMap { $0.accessibilityLabel() }
        return Set(labels).intersection(titles)
    }

    @Test func theChoiceIsKept() throws {
        let name = "ttyrant-panels-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PanelStore(defaults: defaults)
        var changes = 0
        store.onChange = { changes += 1 }
        store.set("git", on: false)
        store.set("git", on: false)
        #expect(changes == 1)
        #expect(PanelStore(defaults: defaults).absent == ["git"])
        store.set("git", on: true)
        #expect(PanelStore(defaults: defaults).absent.isEmpty)
    }

    @Test func aPluginsPanelIsThereOnlyWhileThePluginIsOn() async throws {
        let plugin = FakePlugin()
        let store = PanelStore(
            panels: PanelStore.builtIn + [
                PanelInfo(id: "extra", title: "Extra", icon: .stack, home: DockPlace(.right), isAvailable: { plugin.isOn })
            ])
        #expect(store.available.last?.id == "extra")
        for isOn in [false, true, false] {
            await withCheckedContinuation { done in
                store.onChange = { done.resume() }
                plugin.isOn = isOn
            }
            store.onChange = nil
            #expect(store.available.contains { $0.id == "extra" } == isOn)
            #expect(store.absent == (isOn ? [] : ["extra"]))
        }
        #expect(store.isOn("extra"))
    }

    @Test func theTicketsPanelNeedsAPluginWithTickets() {
        let store = PanelStore(panels: PanelStore.builtIn(with: PluginStore(sources: { [] })))
        #expect(store.absent == ["tickets"])
        #expect(store.available.count == PanelStore.builtIn.count - 1)
    }

    @Test func aPanelTurnedOffLeavesNothingAndComesBackWhereItWas() {
        let (app, controller) = makeApp()
        defer { controller.window?.close() }
        #expect(buttons(in: controller).count == 8)
        controller.movePanel("git", to: DockPlace(.right), at: 1)
        controller.togglePanel("git")
        let places = controller.layout.docks.mapValues(\.panels)

        app.panels.set("git", on: false)
        #expect(!controller.layout.isShowing("git"))
        #expect(buttons(in: controller) == ["Workspaces", "Agents", "Connections", "Macros", "Agent Detail", "Diff", "Tickets"])

        app.panels.set("git", on: true)
        #expect(buttons(in: controller).count == 8)
        #expect(controller.layout.docks.mapValues(\.panels) == places)
        #expect(!controller.layout.isShowing("git"))
    }

    @Test func withEveryPanelOffTheCenterTakesTheStripsRoom() throws {
        let (app, controller) = makeApp()
        defer { controller.window?.close() }
        PanelStore.builtIn.forEach { app.panels.set($0.id, on: false) }
        #expect(buttons(in: controller).isEmpty)
        let pane = try #require(controller.activePane)
        #expect(pane.view.frame.width == 900 - 2 * DockAreaView.gap)
    }

    @Test func openingAPanelThatIsOffTurnsItOn() {
        let (app, controller) = makeApp()
        defer { controller.window?.close() }
        app.panels.set("connections", on: false)
        controller.togglePanel("connections")
        #expect(app.panels.isOn("connections"))
        #expect(controller.layout.isShowing("connections"))
        #expect(buttons(in: controller).contains("Connections"))
    }

    @Test func aWindowOpensWithoutThePanelsThatAreOff() {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        app.panels.set("workspaces", on: false)
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        #expect(!controller.layout.isShowing("workspaces"))
        #expect(!buttons(in: controller).contains("Workspaces"))
    }

    @Test func theToolsMenuListsThePanelsWithTheirChecks() throws {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        app.panels.set("diff", on: false)
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["Workspaces", "Git", "Agents", "Connections", "Macros", "Agent Detail", "Diff", "Tickets"])
        #expect(menu.items.map(\.state) == [.on, .on, .on, .on, .on, .on, .off, .on])
        let git = try #require(menu.items.first { $0.title == "Git" })
        NSApplication.shared.sendAction(try #require(git.action), to: git.target, from: git)
        #expect(!app.panels.isOn("git"))
    }
}
