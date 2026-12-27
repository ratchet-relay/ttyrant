import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AppLinkTests {
    /// As the GitHub plugin's manifest has it.
    private func pullURLs(_ text: String) -> [String] {
        text.matches(of: /https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/pull\/[0-9]+/).map { String($0.output) }
    }

    private func read(_ text: String) throws -> AppLink {
        try AppLink(#require(URL(string: text)), home: "/Users/me", pullURLs: pullURLs)
    }

    private func isRefused(_ text: String) -> Bool {
        guard let url = URL(string: text) else { return true }
        return (try? AppLink(url, home: "/Users/me")) == nil
    }

    @Test func eachLinkIsRead() throws {
        #expect(try read("ttyrant://pr?url=https://github.com/a/b/pull/12") == .pullRequest("https://github.com/a/b/pull/12"))
        #expect(try read("ttyrant://pr?url=https%3A%2F%2Fgithub.com%2Fa%2Fb%2Fpull%2F12%2Ffiles%3Fw%3D1")
            == .pullRequest("https://github.com/a/b/pull/12"))
        #expect(try read("ttyrant://ticket?key=PROJ-123") == .ticket("PROJ-123"))
        #expect(try read("ttyrant://ticket?key=o/r%2349") == .ticket("o/r#49"))
        #expect(try read("ttyrant://session/6F9619FF-8B86-D011-B42D-00C04FC964FF")
            == .session("6f9619ff-8b86-d011-b42d-00c04fc964ff"))
        #expect(try read("ttyrant://open?path=/some/./folder/") == .open(folder: "/some/folder"))
        #expect(try read("ttyrant://open?path=~/work") == .open(folder: "/Users/me/work"))
        #expect(try read("ttyrant://settings/plugins") == .settings(page: "plugins"))
        #expect(try read("ttyrant://settings") == .settings(page: nil))
        #expect(try read("TTYRANT-DEV://command?c=ls%20-al&d=/some/folder") == .command("ls -al", folder: "/some/folder"))
        #expect(try read("ttyrant://command?c=chmod%20+x%20a%26b") == .command("chmod +x a&b", folder: "/Users/me"))
    }

    @Test(arguments: [
        "ttyrant://", "ttyrant://nothing", "ttyrant:command?c=ls", "https://command?c=ls", "ttyrant://me@command?c=ls",
        "ttyrant://command", "ttyrant://command?c=", "ttyrant://command?c=%20", "ttyrant://command/x?c=ls",
        "ttyrant://command?c=ls&c=rm", "ttyrant://command?c=ls&dir=/tmp", "ttyrant://command?c=echo%20a#b",
        "ttyrant://ticket", "ttyrant://ticket?key=", "ttyrant://ticket?key=%20", "ttyrant://ticket/PROJ-1",
        "ttyrant://ticket?key=o/r#49", "ttyrant://ticket?key=A-1&key=A-2", "ttyrant://ticket?key=A-1&run=1",
        "ttyrant://ticket?key=A-1%0A", "ttyrant://ticket?key=A%E2%80%8B-1", "ttyrant://ticket?key=%FF",
        "ttyrant://session/", "ttyrant://session/1", "ttyrant://session/$(ls)", "ttyrant://settings/git?a=b",
        "ttyrant://pr?url=https://example.com/a/b/pull/12", "ttyrant://pr?url=https://github.com/a/b/pull/12x",
        "ttyrant://pr?url=x%20https://github.com/a/b/pull/12",
        "ttyrant://open?path=folder", "ttyrant://open?path=//server/share", "ttyrant://open?path=/tmp/../etc",
        "ttyrant://open?path=file:///tmp", "ttyrant://open?path=~other/x",
    ])
    func wrongAndUnknownLinksAreRefused(_ link: String) {
        #expect(isRefused(link))
    }

    @Test(arguments: [
        "%0A", "%0D", "%09", "%00", "%1B", "%7F", "%C2%85",  // controls
        "%E2%80%8B", "%E2%80%8D", "%EF%BB%BF", "%C2%AD",  // shows nothing
        "%E2%80%AE", "%E2%81%A6",  // turns the text around
        "%E2%80%A8", "%E2%80%A9", "%C2%A0", "%E3%80%80",  // line ends and other spaces
        "%EF%B8%8F", "%E3%85%A4", "%E2%A0%80", "%F3%A0%81%81", "%EE%80%80",
    ])
    func aCharacterThatCanDeceiveIsRefused(_ character: String) {
        #expect(isRefused("ttyrant://command?c=ls\(character)-al"))
        #expect(isRefused("ttyrant://open?path=/tmp/a\(character)b"))
    }

    @Test(arguments: ["%FF", "%C3%28", "%E2%80", "%ED%A0%80"])
    func badEncodingIsRefused(_ bytes: String) {
        #expect(isRefused("ttyrant://command?c=ls\(bytes)"))
    }

    @Test func textInOtherScriptsIsTaken() throws {
        #expect(try read("ttyrant://command?c=echo%20%E6%97%A5%E6%9C%AC%20%C3%A9%20%F0%9F%98%80")
            == .command("echo 日本 é 😀", folder: "/Users/me"))
    }

    @Test func aLinkThatIsTooLongIsRefused() {
        #expect(isRefused("ttyrant://command?c=" + String(repeating: "a", count: AppLink.maxLength)))
    }

    @Test func onlyAFolderOnThisMacPasses() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file")
        try Data().write(to: file)
        try AppLink.checkFolder(folder.path)
        #expect(throws: AppLink.Refusal.self) { try AppLink.checkFolder(file.path) }
        #expect(throws: AppLink.Refusal.self) { try AppLink.checkFolder(folder.path + "/missing") }
        for remote in ["/net/host", "/NET/host/share", "/Network/Servers/a", "/home/me"] {
            #expect(throws: AppLink.Refusal("Its folder is not on this Mac.")) { try AppLink.checkFolder(remote) }
        }
    }

    @Test func aMountedServerIsRefusedByItsPath() {
        let mounts = [(path: "/", isLocal: true), (path: "/Volumes/Share", isLocal: false)]
        // Neither is there: the refusal comes before the look.
        #expect(throws: AppLink.Refusal("Its folder is not on this Mac.")) {
            try AppLink.checkFolder("/volumes/share/x", mounts: mounts)
        }
        #expect(throws: AppLink.Refusal("There is no folder at /Volumes/Shared-not.")) {
            try AppLink.checkFolder("/Volumes/Shared-not", mounts: mounts)
        }
    }
}
