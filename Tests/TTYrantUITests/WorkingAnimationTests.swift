import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// A hosting view that counts how often it is laid out.
private final class CountingHostingView: NSHostingView<AnyView> {
    var layouts = 0

    override func layout() {
        layouts += 1
        super.layout()
    }
}

/// The working animations run in Core Animation: no frame of them goes
/// through SwiftUI, which laid out the whole panel for each.
@MainActor
@Suite(.serialized) struct WorkingAnimationTests {
    private func workingModel() throws -> AgentsPanelModel {
        let store = AgentStore()
        for json in [
            #"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#,
            #"{"hook_event_name":"UserPromptSubmit","prompt":"go","session_id":"s"}"#,
        ] {
            store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
        }
        #expect(store.roster["p"]?.state == .working)
        return AgentsPanelModel(store: store)
    }

    /// How often a view is laid out in two seconds, once it has settled.
    private func layouts(of view: some View) async throws -> Int {
        let host = CountingHostingView(rootView: AnyView(view))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(2500))
        host.layouts = 0
        try await Task.sleep(for: .seconds(2))
        return host.layouts
    }

    /// The times still tick once a second; 30 frames a second would make 60.
    @Test func aWorkingAgentDoesNotLayOutItsPanelsEachFrame() async throws {
        let model = try workingModel()
        #expect(try await layouts(of: AgentDetailView(model: model)) < 15)
        #expect(try await layouts(of: AgentsPanelView(model: model)) < 15)
    }

    @Test func aBusyLampDoesNotLayOutItsPanelEachFrame() async throws {
        #expect(try await layouts(of: LampIcon(icon: .databaseFilled, lamp: .busy)) < 5)
    }
}
