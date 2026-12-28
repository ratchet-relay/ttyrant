import Foundation
import Testing

@testable import Accounts

@Suite struct ClientFileTests {
    /// What is read from a folder whose file has this in it; nil for no file.
    private func secret(_ content: String?) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ttyrant-client-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try content.map { try Data($0.utf8).write(to: folder.appending(path: "client.json")) }
        return ClientFile.secret(in: folder)
    }

    @Test func readsTheSecret() throws {
        #expect(try secret("{\"secret\": \"made-up\"}\n") == "made-up")
    }

    @Test(arguments: [nil, "", "{\"secret\": \"\"}", "{\"secret\": \"made-", "{}", "{\"secret\": 1}", "[]", "made-up"])
    func aBuildWithoutAUsableOneCannotSignIn(_ content: String?) throws {
        #expect(try !GitHubApp(id: "id", secret: secret(content)).canSignIn)
    }
}
