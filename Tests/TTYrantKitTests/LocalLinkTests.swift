import Foundation
import Testing
@testable import TTYrantKit

@Suite struct LocalLinkTests {
    private func repository() throws -> URL {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-links-\(UUID().uuidString)").resolvingSymlinksInPath()
        let deep = repo.appendingPathComponent("ratchet-spring/src/main/java/io/ratchet/listener")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("other/listener"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("ratchet-spring/x/listener"), withIntermediateDirectories: true)
        try Data().write(to: deep.appendingPathComponent("Acknowledgment.java"))
        try Data().write(to: repo.appendingPathComponent("other/listener/Acknowledgment.java"))
        try Data().write(to: repo.appendingPathComponent("ratchet-spring/x/listener/Acknowledgment.java"))
        try Data().write(to: repo.appendingPathComponent("README.md"))
        try #require(Git.run(["init", "--quiet"], in: repo.path) != nil)
        try #require(Git.run(["add", "."], in: repo.path) != nil)
        return repo
    }

    @Test func aShortenedPathFindsTheTrackedFileItMeans() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let shell = FileManager.default.temporaryDirectory.path
        // From where Claude works, not the shell's folder; the shortest match wins.
        #expect(
            LocalLink.resolve("ratchet-spring/.../listener/Acknowledgment.java", in: [repo.path, shell])
                == repo.appendingPathComponent("ratchet-spring/x/listener/Acknowledgment.java").path)
        // From a folder inside the repository, its top is tried too.
        #expect(
            LocalLink.resolve("other/…/Acknowledgment.java:42", in: [repo.appendingPathComponent("ratchet-spring").path])
                == repo.appendingPathComponent("other/listener/Acknowledgment.java").path)
        // Absolute and shortened.
        #expect(
            LocalLink.resolve("\(repo.path)/ratchet-spring/.../io/ratchet/listener/Acknowledgment.java", in: [])
                == repo.appendingPathComponent("ratchet-spring/src/main/java/io/ratchet/listener/Acknowledgment.java").path)
        #expect(LocalLink.resolve("ratchet-spring/.../Missing.java", in: [repo.path]) == nil)
    }

    @Test func aPlainPathIsTriedInEachFolderWithoutItsLineNumber() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let nested = repo.appendingPathComponent("other").path
        #expect(LocalLink.resolve("README.md:12:3", in: [nested]) == repo.appendingPathComponent("README.md").path)
        #expect(LocalLink.resolve("listener/Acknowledgment.java", in: [nested])
            == repo.appendingPathComponent("other/listener/Acknowledgment.java").path)
        #expect(LocalLink.resolve("\(repo.path)/README.md", in: []) == repo.appendingPathComponent("README.md").path)
        #expect(LocalLink.resolve("nope.txt", in: [repo.path]) == nil)
    }

    @Test func aPositionIsOnlyTrailingNumbers() {
        #expect(LocalLink.withoutPosition("a.swift:12") == "a.swift")
        #expect(LocalLink.withoutPosition("a.swift:12:5") == "a.swift")
        #expect(LocalLink.withoutPosition("a:b.swift") == "a:b.swift")
        #expect(LocalLink.withoutPosition("a.swift:") == "a.swift:")
    }
}
