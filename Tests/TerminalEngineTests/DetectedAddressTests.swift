import Foundation
import Testing
@testable import TerminalEngine

struct DetectedAddressTests {
    /// The address at the first place `at` is in `line`: its text and what it is.
    private func find(_ line: String, at: String, files: Set<String> = []) throws -> (String, DetectedAddress)? {
        let start = try #require(line.range(of: at)).lowerBound
        let characters = Array(line)
        let found = DetectedLink.address(
            in: characters, at: line.distance(from: line.startIndex, to: start), isLocalFile: files.contains)
        return found.map { (String(characters[$0.range]), $0.address) }
    }

    private func expectWeb(_ line: String, at: String, _ text: String, url: String? = nil) throws {
        let found = try find(line, at: at)
        #expect(found?.0 == text)
        #expect(found?.1 == .web(try #require(URL(string: url ?? text))))
    }

    @Test func aWebAddressIsFoundWhole() throws {
        try expectWeb("see https://example.com/a?b=c#d.", at: "example", "https://example.com/a?b=c#d")
        try expectWeb("[docs](https://example.com/a_(b))", at: "a_", "https://example.com/a_(b)")
        try expectWeb("url=http://localhost:8080/x", at: "local", "http://localhost:8080/x")
        try expectWeb("│https://example.com/é│", at: "h", "https://example.com/é")
        try expectWeb("(github.com/a/b)", at: "a/b", "github.com/a/b", url: "https://github.com/a/b")
        #expect(try find("url=http://localhost", at: "url") == nil)
        #expect(try find("see https://example.com.", at: "see") == nil)
        #expect(try find("https:// nothing", at: "https") == nil)
        #expect(try find("example.com/x", at: "x", files: ["example.com/x"]) == nil)
        #expect(try find("ftp://example.com/x", at: "example") == nil)
    }

    @Test func anEmailAddressIsFoundWhole() throws {
        for line in ["Author: Jo <jo.b+x@mail.example.com>", "mailto:jo.b+x@mail.example.com.", "to:jo.b+x@mail.example.com:"] {
            let found = try find(line, at: "mail.")
            #expect(found?.0 == "jo.b+x@mail.example.com")
            #expect(found?.1 == .email("jo.b+x@mail.example.com"))
        }
    }

    @Test func aUserAndHostInSomethingElseIsNoEmail() throws {
        for line in ["git@github.com:owner/repo.git", "postgres://me:pw@github.com/db", "ssh://git@github.com", "npm/x@github.com"] {
            #expect(try find(line, at: "github") == nil, "\(line)")
        }
        #expect(try find("https://me@github.com/x", at: "github")?.0 == "https://me@github.com/x")
    }

    @Test func aPathIsFoundWithItsLineNumber() {
        func path(_ line: String, _ index: Int) -> String? { DetectedLink.path(in: Array(line), at: index)?.path }
        #expect(path("Sources/a.swift:12:5: error", 3) == "Sources/a.swift:12:5")
        #expect(path("see (~/x/b.txt).", 8) == "~/x/b.txt")
        #expect(path("in a/…/c.java, now", 4) == "a/…/c.java")
        #expect(path("a ../.. b", 4) == nil)
        #expect(path("a b", 1) == nil)
    }

    @Test func aHyperlinksTargetIsReadToo() throws {
        #expect(DetectedLink.address(ofHyperlink: "https://example.com") == .web(try #require(URL(string: "https://example.com"))))
        #expect(DetectedLink.address(ofHyperlink: "mailto:jo@example.com?subject=x") == .email("jo@example.com"))
        #expect(DetectedLink.address(ofHyperlink: "mailto:jo@example.com%0AX:y") == nil)
        #expect(DetectedLink.address(ofHyperlink: "file:///etc/hosts") == .file("/etc/hosts", isDirectory: false))
        #expect(DetectedLink.address(ofHyperlink: "file:///etc/no-such-file") == nil)
    }
}
