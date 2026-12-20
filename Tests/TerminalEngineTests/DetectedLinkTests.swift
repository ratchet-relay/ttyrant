import Foundation
import Testing
@testable import TerminalEngine

struct DetectedLinkTests {
    private func web(_ text: String, files: Set<String> = []) -> String? {
        DetectedLink.webURL(text, isLocalFile: files.contains)?.absoluteString
    }

    @Test func aHostAndPathWithoutASchemeIsAWebPage() {
        // As it was written in a reply, a sentence's period after it.
        #expect(web("developer.apple.com/account.") == "https://developer.apple.com/account")
        #expect(web("github.com/willfitch/ttyrant/pull/23,") == "https://github.com/willfitch/ttyrant/pull/23")
        #expect(web("www.example.co.uk") == "https://www.example.co.uk")
        #expect(web("example.com:8080/a?b=c#d") == "https://example.com:8080/a?b=c#d")
        #expect(web("(see docs.swift.org/x)") == nil)  // the matcher never hands over the opening bracket
        #expect(web("docs.swift.org/x)") == "https://docs.swift.org/x")
    }

    @Test func aURLLosesTheSentencesPunctuation() {
        #expect(web("https://example.com/a.") == "https://example.com/a")
        #expect(web("https://en.wikipedia.org/wiki/Foo_(bar)") == nil)  // balanced: left to the terminal
        #expect(web("https://en.wikipedia.org/wiki/Foo_(bar)).") == "https://en.wikipedia.org/wiki/Foo_(bar)")
        #expect(web("https://example.com/a") == nil)  // already right: left to the terminal
        #expect(web("ftp://example.com/a.") == nil)
    }

    @Test func filesStayFiles() {
        #expect(web("notes.md") == nil)
        #expect(web("Sources/main.rs") == nil)
        #expect(web("build.sh") == nil)
        #expect(web("./example.com/x") == nil)
        #expect(web("/etc/hosts") == nil)
        #expect(web("~/site.com") == nil)
        #expect(web("version.txt") == nil)
        // A folder named like a site, in the shell's directory, is the folder.
        #expect(web("example.com/index.html", files: ["example.com/index.html"]) == nil)
        #expect(web("1.2.3") == nil)
    }
}
