import Foundation
import Testing
@testable import TTYrantKit

@Suite struct SilentClaudesTests {
    private let start = Date(timeIntervalSince1970: 1000)

    @Test(arguments: [
        ["/Users/me/.local/bin/claude"], ["claude", "--settings", "/s.json", "--resume", "abc"],
        ["node", "/opt/homebrew/bin/claude"], ["/bin/sh", "/share/bin/claude", "fix it"],
        ["claude", "--", "-p"], ["claude", "explain", "mcp"],
    ])
    func aClaudeTheUserTalksToIsASession(arguments: [String]) {
        #expect(ClaudeCommand.isSession(arguments: arguments))
    }

    @Test(arguments: [
        [], ["zsh"], ["vim", "claude"], ["claude", "-p", "hi"], ["claude", "--version"],
        ["claude", "--settings", "/s.json", "mcp", "list"], ["claude", "update"], ["claude-helper"],
    ])
    func otherProgramsAndOneOffRunsAreNot(arguments: [String]) {
        #expect(!ClaudeCommand.isSession(arguments: arguments))
    }

    @Test func aClaudeIsSilentOnceItHasHadTimeToReport() {
        var silent = SilentClaudes()
        silent.look(running: ["a", "b"], reporting: ["b"], at: start)
        #expect(silent.panes == [])
        silent.look(running: ["a", "b"], reporting: ["b"], at: start + 19)
        #expect(silent.panes == [])
        silent.look(running: ["a", "b"], reporting: ["b"], at: start + 20)
        #expect(silent.panes == ["a"])
        silent.look(running: ["a", "b"], reporting: ["a", "b"], at: start + 25)
        #expect(silent.panes == [])
    }

    /// Ending one session to resume another drops the agent for a moment.
    @Test func aClaudeHeardFromIsNotSilentLater() {
        var silent = SilentClaudes()
        silent.look(running: ["a"], reporting: ["a"], at: start)
        silent.look(running: ["a"], reporting: [], at: start + 60)
        #expect(silent.panes == [])
    }

    @Test func theNextClaudeInAPaneGetsItsOwnTime() {
        var silent = SilentClaudes()
        silent.look(running: ["a"], reporting: ["a"], at: start)
        silent.look(running: [], reporting: [], at: start + 30)
        silent.look(running: ["a"], reporting: [], at: start + 35)
        silent.look(running: ["a"], reporting: [], at: start + 50)
        #expect(silent.panes == [])
        silent.look(running: ["a"], reporting: [], at: start + 55)
        #expect(silent.panes == ["a"])
    }
}
