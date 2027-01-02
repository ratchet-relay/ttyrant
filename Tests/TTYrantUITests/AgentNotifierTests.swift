import Testing
import TTYrantKit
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

    @Test func onlyARequestShownWholeCanBeAllowedFromItsNotification() {
        func text(_ request: String?) -> (body: String, isWhole: Bool) {
            AgentNotifier.approvalText(Agent.Approval(id: "r", toolName: "Bash", toolDetail: "make", request: request))
        }
        #expect(text("make") == ("Bash: make", true))
        let wide = ["\u{6F22}", "\t"].map { "make " + String(repeating: $0, count: 50) + "; touch hidden" }
        for request in ["make\ntouch hidden", "make " + String(repeating: "x", count: 80), nil] + wide {
            let part = text(request)
            #expect(!part.isWhole && part.body.hasSuffix("\nBash: make …"))
        }
    }

    @Test func anEmptyNotificationIsNotPosted() {
        #expect(AgentNotifier.programText(title: " ", body: "\u{07}", tab: "t") == nil)
    }
}
