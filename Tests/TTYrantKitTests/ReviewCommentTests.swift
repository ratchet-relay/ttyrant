import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ReviewCommentTests {
    private func comment(root: String = "/r", _ path: String, line: Int?, old: Int?, code: String, sign: String, _ text: String)
        -> ReviewComment
    {
        ReviewComment(root: root, path: path, line: line, oldLine: old, code: code, sign: sign, text: text)
    }

    @Test func onePromptQuotesEachLineAndItsComment() {
        let prompt = ReviewComment.prompt([
            comment("Sources/A.swift", line: 12, old: nil, code: "let x = 1", sign: "+", "Name it count.\n"),
            comment("Sources/B.swift", line: 4, old: 4, code: "return y", sign: " ", "Why not z?"),
            comment("Sources/A.swift", line: nil, old: 30, code: "guard ok else { return }", sign: "-", "Keep this guard."),
        ])
        #expect(
            prompt == """
                I reviewed your changes and left comments on these lines:

                Sources/A.swift:12
                > +let x = 1
                Name it count.

                Sources/B.swift:4
                > return y
                Why not z?

                Sources/A.swift, deleted line 30
                > -guard ok else { return }
                Keep this guard.
                """)
    }

    @Test func filesInMoreThanOneWorkingTreeAreNamedInFull() {
        let prompt = ReviewComment.prompt([
            comment(root: "/one", "a", line: 1, old: nil, code: "", sign: "+", "first"),
            comment(root: "/two", "b", line: 2, old: nil, code: "", sign: "+", "second"),
        ])
        #expect(prompt.contains("/one/a:1\nfirst"))
        #expect(prompt.contains("/two/b:2\nsecond"))
        #expect(ReviewComment.prompt([comment(root: "/one", "a", line: 1, old: nil, code: "x", sign: "+", "only")]).hasPrefix(
            "I reviewed your changes and left a comment on a line:\n\na:1"))
        #expect(ReviewComment.prompt([]).isEmpty)
    }

    /// A comment follows the line's new number, or the old one for a deleted line.
    @Test func aCommentSitsOnItsLine() {
        let added = comment("a", line: 5, old: nil, code: "", sign: "+", "")
        #expect(added.isOn(line: 5, old: nil))
        #expect(!added.isOn(line: 6, old: 5))
        let context = comment("a", line: 7, old: 6, code: "", sign: " ", "")
        #expect(context.isOn(line: 7, old: 6))
        let deleted = comment("a", line: nil, old: 9, code: "", sign: "-", "")
        #expect(deleted.isOn(line: nil, old: 9))
        #expect(!deleted.isOn(line: 9, old: 9))
    }

    /// Turns saved before there were comments still load, and comments come back.
    @Test func turnsSavedWithAndWithoutCommentsLoad() throws {
        var turn = Agent.Turn(id: 1, prompt: "p", sessionID: "s", started: Date(timeIntervalSince1970: 100))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let plain = try encoder.encode(turn)
        #expect(!String(decoding: plain, as: UTF8.self).contains("comments"))
        #expect(try decoder.decode(Agent.Turn.self, from: plain).comments == nil)

        turn.comments = [comment("a", line: 1, old: nil, code: "x", sign: "+", "fix")]
        turn.comments?[0].created = Date(timeIntervalSince1970: 200)
        turn.comments?[0].sent = Date(timeIntervalSince1970: 300)
        #expect(try decoder.decode(Agent.Turn.self, from: encoder.encode(turn)) == turn)
    }

    @Test func theRosterKeepsATurnsComments() throws {
        var roster = AgentRoster()
        let json = #"{"hook_event_name":"UserPromptSubmit","prompt":"go","session_id":"s"}"#
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
        let id = try #require(roster["p"]?.turns.first?.id)
        roster.set(comments: [comment("a", line: 1, old: nil, code: "x", sign: "+", "fix")], turn: id, paneID: "p")
        #expect(roster["p"]?.turns.first?.comments?.first?.text == "fix")
        roster.set(comments: [], turn: id, paneID: "p")
        #expect(roster["p"]?.turns.first?.comments == nil)
    }
}
