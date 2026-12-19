import Testing
@testable import TTYrantKit

@Suite struct PathDisplayTests {
    @Test func theHomeDirectoryIsWrittenAsATilde() {
        #expect(PathDisplay.abbreviated("/Users/me", home: "/Users/me") == "~")
        #expect(PathDisplay.abbreviated("/Users/me/projects/x", home: "/Users/me") == "~/projects/x")
        #expect(PathDisplay.abbreviated("/Users/me/projects/x", home: "/Users/me/") == "~/projects/x")
    }

    @Test func otherPathsAreShownWhole() {
        #expect(PathDisplay.abbreviated("/Users/melanie/x", home: "/Users/me") == "/Users/melanie/x")
        #expect(PathDisplay.abbreviated("/tmp", home: "/Users/me") == "/tmp")
        #expect(PathDisplay.abbreviated("/tmp", home: "/") == "/tmp")
        #expect(PathDisplay.abbreviated("/tmp", home: "") == "/tmp")
    }
}
