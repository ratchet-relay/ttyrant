import Testing
@testable import TTYrantKit

@Suite struct ShellQuoteTests {
    @Test func aPathStaysOneWord() {
        #expect(ShellQuote.escaped("/Users/me/shot.png") == "/Users/me/shot.png")
        #expect(ShellQuote.escaped("/Users/me/Screenshot 2026-12-19 at 7.01.02 PM.png")
            == "/Users/me/Screenshot\\ 2026-12-19\\ at\\ 7.01.02\\ PM.png")
        #expect(ShellQuote.escaped("/tmp/it's $HOME (1)&.png") == "/tmp/it\\'s\\ \\$HOME\\ \\(1\\)\\&.png")
        #expect(ShellQuote.escaped("/tmp/été.png") == "/tmp/été.png")
        #expect(ShellQuote.escaped("~odd") == "\\~odd")
        #expect(ShellQuote.escaped("a\nb") == "a'\n'b")
    }
}
