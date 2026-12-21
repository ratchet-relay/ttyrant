import Testing
@testable import TTYrantUI

@Suite struct AgentNotifierTests {
    @Test func aProgramsNotificationWithoutATitleTakesTheTabs() {
        let text = AgentNotifier.programText(title: "", body: "hello", tab: "zsh — ~/src")
        #expect(text?.title == "zsh — ~/src")
        #expect(text?.body == "hello")
    }

    @Test func controlCharactersAreTakenOutAndTheTextIsCut() {
        let text = AgentNotifier.programText(
            title: " Build\u{1b}[31m ", body: "line\none\u{07}" + String(repeating: "x", count: 400), tab: "t")
        #expect(text?.title == "Build[31m")
        #expect(text?.body.hasPrefix("lineone") == true)
        #expect(text?.body.count == 300)
    }

    @Test func anEmptyNotificationIsNotPosted() {
        #expect(AgentNotifier.programText(title: " ", body: "\u{07}", tab: "t") == nil)
    }
}
