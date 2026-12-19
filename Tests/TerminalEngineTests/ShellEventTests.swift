import Testing
@testable import TerminalEngine

@Suite struct ShellEventTests {
    private func event(_ payload: String) -> ShellEvent? { ShellEvent(osc133: Array(payload.utf8)) }

    @Test func readsThePromptAndCommandMarks() {
        #expect(event("A") == .promptStarted)
        #expect(event("A;k=i") == .promptStarted)
        #expect(event("C") == .commandStarted)
        #expect(event("D;3") == .commandFinished(exitCode: 3))
        #expect(event("D") == .commandFinished(exitCode: nil))
    }

    @Test func ignoresOtherMarks() {
        #expect(event("B") == nil)
        #expect(event("") == nil)
    }
}
