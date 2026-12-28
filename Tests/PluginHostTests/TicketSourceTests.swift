import Foundation
import PluginKit
import Testing
@testable import PluginHost

private final class Here {}

/// What the app asks a plugin with tickets, and what it takes for an answer.
@Suite(.endsWhenStuck) struct TicketSourceTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-host-\(UUID().uuidString)")

    /// A plugin that answers every call with `result`, and keeps what it was asked.
    private func makeSource(answering result: String, provides: JSON = ["tickets": ["capabilities": ["search"]]]) throws -> TicketSource? {
        let script = """
            read -r line
            echo '{"jsonrpc":"2.0","id":0,"result":{"api":1,"id":"test-plugin","version":"1.0.0"}}'
            while read -r line; do
              printf '%s\\n' "$line" >> '\(root.path)/asked'
              id=$(printf '%s' "$line" | sed 's/.*"id":\\([0-9][0-9]*\\).*/\\1/')
              printf '{"jsonrpc":"2.0","id":%s,"result":%s}\\n' "$id" '\(result)'
            done
            """
        let plugin = try Rig.makePlugin(in: root, script: script, manifest: ["provides": provides])
        return TicketSource(
            PluginSupervisor(plugin, isOn: true, folders: PluginFolders(root: root), appVersion: "0.0.0"))
    }

    private var asked: String { (try? String(contentsOf: root.appendingPathComponent("asked"), encoding: .utf8)) ?? "" }

    private static func ticket(url: String = "https://example.com/1", title: String = "One") -> String {
        """
        {"id":"1","key":"P-1","title":"\(title)","url":"\(url)","status":{"name":"Doing","category":"in_progress"},"later":1}
        """
    }

    @Test func aTicketIsReadAndThePluginGetsNoCredentials() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: "{\"ticket\":\(Self.ticket())}"))
        let answer = try await source.resolve("P-1", from: .prompt, remote: "https://me:secret@example.com/a/b.git")
        #expect(answer.ticket?.status == .init(name: "Doing", category: .inProgress))
        #expect(asked.contains("tickets/resolve"))
        #expect(asked.contains("\"https://example.com/a/b.git\""))
        #expect(!asked.contains("secret"))
    }

    @Test(arguments: [
        "{\"ticket\":\(ticket(url: "file:///etc/passwd"))}", "{\"ticket\":\(ticket(title: ""))}", "{\"ticket\":{\"id\":\"1\"}}", "[]",
    ])
    func whatIsNoTicketIsNotTaken(_ result: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: result))
        await #expect(throws: TicketSource.BadAnswer.self) { try await source.ticket("1") }
    }

    @Test func aSearchIsOnlyForThoseThatDeclareIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: "{\"tickets\":[]}", provides: ["tickets": ["capabilities": []]]))
        #expect(await failure { try await source.search("x", remote: nil) } == .notDeclared)
    }

    @Test func aPluginFillsTheBlanksOfItsPatterns() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: #"{"project":["APP","WEB"]}"#))
        #expect(try await source.blanks() == ["project": ["APP", "WEB"]])
        #expect(asked.contains("tickets/blanks"))
    }

    private static let readsComments: JSON = ["tickets": ["capabilities": ["comments.read"]]]

    @Test func commentsAreReadWithWhatTheyAnswer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let result = """
            {"comments":[{"id":"1","author":{"name":"dana"},"body":"One"},{"id":"2","parent":"1","body":"Two"}],"omitted":3}
            """
        let source = try #require(try makeSource(answering: result, provides: Self.readsComments))
        #expect(source.readsComments)
        let answer = try await source.comments(on: "P-1")
        #expect(answer.comments == [
            TicketComment(id: "1", author: .init(name: "dana"), body: "One"), TicketComment(id: "2", parent: "1", body: "Two"),
        ])
        #expect(answer.omitted == 3)
        #expect(asked.contains("tickets/comments"))
    }

    @Test(arguments: [
        #"{"comments":[{"id":"1","body":"One"},{"id":"1","body":"Two"}]}"#, #"{"comments":[{"id":"","body":"One"}]}"#, "{}",
    ])
    func commentsThatCannotBeToldApartAreNotTaken(_ result: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: result, provides: Self.readsComments))
        await #expect(throws: TicketSource.BadAnswer.self) { try await source.comments(on: "1") }
    }

    @Test func commentsAreOnlyForThoseThatDeclareThem() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: #"{"comments":[]}"#))
        #expect(!source.readsComments)
        #expect(await failure { try await source.comments(on: "1") } == .notDeclared)
    }

    private static let changes: JSON = ["tickets": ["capabilities": ["status.change", "comments.add"]]]

    @Test func theMovesOfATicketAreRead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let result = """
            {"moves":[{"id":"31","name":"Resolve","status":{"name":"Done","category":"done"}},{"id":"41","name":"Close","asksForMore":true}]}
            """
        let source = try #require(try makeSource(answering: result, provides: Self.changes))
        #expect(source.changesStatus && source.addsComments && !source.replies)
        #expect(try await source.moves(of: "P-1").moves == [
            TicketMove(id: "31", name: "Resolve", status: .init(name: "Done", category: .done)),
            TicketMove(id: "41", name: "Close", asksForMore: true),
        ])
        #expect(asked.contains("tickets/moves"))
    }

    @Test(arguments: [
        #"{"moves":[{"id":"1","name":"A"},{"id":"1","name":"B"}]}"#, #"{"moves":[{"id":"","name":"A"}]}"#,
        #"{"moves":[{"id":"1","name":""}]}"#, "{}",
    ])
    func movesThatCannotBeToldApartAreNotTaken(_ result: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: result, provides: Self.changes))
        await #expect(throws: TicketSource.BadAnswer()) { try await source.moves(of: "1") }
    }

    @Test func aTicketIsMovedAndCommentedOn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: #"{"outcome":"refused","message":"No."}"#, provides: Self.changes))
        #expect(try await source.move("P-1", by: "31") == TicketChange(.refused, message: "No."))
        #expect(asked.contains("tickets/move\"") && asked.contains("\"move\":\"31\""))
        #expect(try await source.addComment("Hello", to: "P-1").outcome == .refused)
        #expect(asked.contains("tickets/addComment") && asked.contains("\"body\":\"Hello\"") && !asked.contains("parent"))
    }

    @Test func anAnswerToAChangeThatCannotBeReadMayHaveGoneThrough() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: #"{"outcome":"perhaps"}"#, provides: Self.changes))
        await #expect(throws: TicketSource.BadAnswer(mayHaveChanged: true)) { try await source.move("P-1", by: "31") }
        await #expect(throws: TicketSource.BadAnswer(mayHaveChanged: true)) { try await source.addComment("Hello", to: "P-1") }
    }

    @Test func aReplyIsOnlyForThoseThatDeclareItAndNeverSentWithoutItsParent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let flat = try #require(try makeSource(answering: #"{"outcome":"done"}"#, provides: Self.changes))
        #expect(await failure { try await flat.addComment("Yes", to: "P-1", under: "7") } == .notDeclared)
        #expect(asked.isEmpty)
        let provides: JSON = ["tickets": ["capabilities": ["comments.add", "comments.reply"]]]
        let threaded = try #require(try makeSource(answering: #"{"outcome":"done"}"#, provides: provides))
        #expect(threaded.replies && !threaded.changesStatus)
        #expect(try await threaded.addComment("Yes", to: "P-1", under: "7") == TicketChange(.done))
        #expect(asked.contains("\"parent\":\"7\""))
    }

    @Test func changesAreOnlyForThoseThatDeclareThem() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try #require(try makeSource(answering: #"{"outcome":"done"}"#))
        #expect(!source.changesStatus && !source.addsComments && !source.replies)
        #expect(await failure { try await source.moves(of: "1") } == .notDeclared)
        #expect(await failure { try await source.move("1", by: "2") } == .notDeclared)
        #expect(await failure { try await source.addComment("Hello", to: "1") } == .notDeclared)
        #expect(asked.isEmpty)
    }

    @Test func aPluginWithoutTicketsIsNoSource() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try makeSource(answering: "{}", provides: ["other": [:]]) == nil)
    }

    @Test(arguments: [
        ("git@github.com:a/b.git", "git@github.com:a/b.git"), ("https://token@github.com/a/b", "https://github.com/a/b"),
        ("ssh://git@host/a/b", "ssh://host/a/b"), ("https://host/a@b", "https://host/a@b"),
    ])
    func credentials(_ remote: String, _ expected: String) {
        #expect(TicketSource.withoutCredentials(remote) == expected)
    }

    /// The real program, as far as it gets without an account. It is kept from the GitHub CLI on
    /// this Mac: it would run it, and ask GitHub as whoever is signed in to it.
    @Test func gitHubIssuesSaysThatNobodyIsSignedIn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plugin = try Plugin(
            folder: sources.appendingPathComponent("Plugins/github"),
            programFolder: Bundle(for: Here.self).bundleURL.deletingLastPathComponent())
        var limits = PluginConnection.Limits()
        limits.programFolders = ["/usr/bin", "/bin"]
        let supervisor = PluginSupervisor(
            plugin, isOn: true, folders: PluginFolders(root: root), appVersion: "0.0.0", limits: limits)
        defer { supervisor.turn(on: false) }
        let source = try #require(TicketSource(supervisor))
        #expect(try await source.standing(remote: nil).state == .signedOut)
        let remote = "git@github.com:octo/app.git"
        #expect(try await source.resolve("#1", from: .prompt, remote: remote).standing?.state == .signedOut)
        #expect(try await source.ticket("octo/app#1").standing?.state == .signedOut)
        #expect(try await source.search("login", remote: remote).standing?.state == .signedOut)
        #expect(try await source.comments(on: "octo/app#1").standing?.state == .signedOut)
        #expect(try await source.moves(of: "octo/app#1").standing?.state == .signedOut)
        #expect(try await source.move("octo/app#1", by: "reopen").standing?.state == .signedOut)
        #expect(try await source.addComment("Hello", to: "octo/app#1").standing?.state == .signedOut)
        #expect(try await source.resolve("#1", from: .prompt, remote: nil) == TicketAnswer())
    }
}
