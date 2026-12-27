import AppKit
import TerminalEngine
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct TerminalMenuTests {
    private func menu(_ pane: TerminalPane, _ context: TerminalMenuContext) throws -> NSMenu {
        try #require(pane.terminalEngine(pane.engine, menuFor: context))
    }

    @Test func theMenuFitsWhatWasClicked() async throws {
        let pane = TerminalPane(id: PaneID(), directory: nil, appearance: Appearance())
        defer { pane.terminate() }
        /// The groups that come before the ones every menu ends with.
        func groups(_ context: TerminalMenuContext) throws -> [String] {
            let titles = try menu(pane, context).items.map { $0.isSeparatorItem ? "|" : $0.title }
            let groups = titles.joined(separator: ",").components(separatedBy: ",|,")
            #expect(groups.suffix(2) == ["Split Right,Split Down", "Clear"])
            return Array(groups.dropLast(2))
        }
        let url = try #require(URL(string: "https://example.com"))
        #expect(try groups(.init()) == ["Copy,Paste"])
        #expect(try groups(.init(output: CommandOutput(promptRow: 0))) == ["Copy,Paste,Copy Command Output"])
        #expect(try groups(.init(selection: "two words", canCopy: true)) == ["Search with Google", "Copy,Paste"])
        #expect(try groups(.init(address: .web(url), selection: "example.com", canCopy: true))
            == ["Open Link,Copy Link Address", "Copy,Paste"])
        #expect(try groups(.init(address: .email("a@b.co"), selection: "a@b.co", canCopy: true))
            == ["Compose Email,Add to Contacts", "Copy,Paste"])
        #expect(try groups(.init(address: .file("/a/b.txt", isDirectory: false), selection: "b.txt", canCopy: true))
            == ["Open File,Reveal in Finder,Copy Path", "Copy,Paste"])
        #expect(try groups(.init(address: .file("/a/b.d", isDirectory: true), selection: "b.d", canCopy: true))
            == ["Open in New Tab,Reveal in Finder,Copy Path", "Copy,Paste"])
        #expect(try menu(pane, .init()).item(withTitle: "Copy")?.isEnabled == false)
    }

    /// The page is typed at a prompt, never into a running program.
    @Test func theManPageOpensInASplitWhileAProgramRuns() async throws {
        let pane = TerminalPane(id: PaneID(), directory: nil, appearance: Appearance(), startupCommand: sleepsForGood)
        defer { pane.terminate() }
        await waitUntil { pane.hasForegroundJob && pane.busyWith == "sleep" }
        try #require(pane.busyWith == "sleep", "On screen: \(pane.engine.transcript(maxLines: 40) ?? "nothing")")
        var splits: [String] = []
        pane.onSplit = { splits.append("\($0) \($1 ?? "-")") }
        let busy = try menu(pane, .init(selection: "ls", canCopy: true))
        for title in ["Open Man Page in Split", "Split Right", "Split Down"] {
            let item = try #require(busy.item(withTitle: title))
            _ = item.target?.perform(item.action)
        }
        #expect(splits == ["horizontal man ls", "horizontal -", "vertical -"])
    }

    /// As when a shell's startup files ask something: the answer is the
    /// user's, not the command that is to run once there is a prompt.
    @Test func theStartupCommandWaitsForAStartupThatReadsInput() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("asking-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // Longer than a shell without our integration is given to start.
        for file in [".zshrc", ".bash_profile"] {
            try Data("SECONDS=0; while [ $SECONDS -lt 5 ]; do read -t 1 answer; done\n".utf8)
                .write(to: home.appendingPathComponent(file))
        }
        let pane = TerminalPane(
            id: PaneID(), directory: nil, appearance: Appearance(), startupCommand: sleepsForGood,
            extraEnvironment: ["HOME": home.path, "ZDOTDIR": home.path])
        defer { pane.terminate() }
        await waitUntil { pane.busyWith == "sleep" }
        #expect(pane.busyWith == "sleep", "On screen: \(pane.engine.transcript(maxLines: 40) ?? "nothing")")
    }
}
