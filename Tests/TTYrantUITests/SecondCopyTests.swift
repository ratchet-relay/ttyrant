import AppKit
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct SecondCopyTests {
    /// All windows closed, the app still runs: a second copy that is started
    /// must not end with nothing on screen.
    @Test func aWindowIsOpenedOnlyWhenThereIsNone() throws {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        func opened() -> [NSWindow] {
            NSApp.windows.filter {
                !before.contains(ObjectIdentifier($0)) && $0.windowController is TerminalWindowController
            }
        }
        app.showAWindow()
        let window = try #require(opened().first)
        defer { window.close() }
        app.showAWindow()
        #expect(opened().count == 1)
    }
}
