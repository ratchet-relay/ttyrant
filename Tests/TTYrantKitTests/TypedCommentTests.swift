import Foundation
import Testing
@testable import TTYrantKit

@Suite struct TypedCommentTests {
    private func typed(_ comment: ReviewComment) -> ReviewComment {
        var comment = comment
        comment.typed = Date(timeIntervalSince1970: 1)
        return comment
    }

    private let comment = ReviewComment(root: "/r", path: "a.swift", line: 3, oldLine: nil, code: "x", sign: "+", text: "Why  this\nname?")
    private let reverted = ReviewComment.note(.reverted, root: "/r", path: "b.swift")
    private let other = ReviewComment.note(.reverted, root: "/r", path: "c.swift")

    @Test func aCommentIsInAPromptWhateverItsSpacingAndANoteOnlyOnItsOwnLine() {
        let prompt = ReviewComment.prompt([comment, reverted])
        #expect(comment.isIn(prompt: prompt))
        #expect(comment.isIn(prompt: "<pasted_content>\nWhy this name?   and more\n</pasted_content>"))
        #expect(reverted.isIn(prompt: prompt))
        #expect(reverted.isIn(prompt: "- /r/b.swift"))
        // Named only in a comment's place, the file was not said to be reverted.
        #expect(!reverted.isIn(prompt: "b.swift:3\nWhy this name?"))
        #expect(!other.isIn(prompt: prompt))
    }

    @Test func theNextPromptSendsTheTypedCommentsItHoldsAndReturnsTheRest() throws {
        var agent = Agent(paneID: "p", since: Date())
        agent.begin(turn: "first", at: Date(timeIntervalSince1970: 10))
        let unsent = ReviewComment(root: "/r", path: "d.swift", line: 1, oldLine: nil, code: "", sign: " ", text: "later")
        agent.turns[0].comments = [typed(comment), typed(reverted), typed(other), unsent]

        // The user deleted the line about c.swift before sending.
        let submitted = ReviewComment.prompt([comment, reverted])
        let at = Date(timeIntervalSince1970: 20)
        agent.begin(turn: submitted, at: at)

        let comments = try #require(agent.turns[0].comments)
        #expect(comments.map { $0.sent } == [at, at, nil, nil])
        #expect(comments.allSatisfy { $0.typed == nil })
        #expect(comments[2].isUnsent)
        #expect(agent.turns.count == 2)
    }

    @Test func aPromptWithoutThemReturnsEveryTypedComment() throws {
        var agent = Agent(paneID: "p", since: Date())
        agent.begin(turn: "first", at: Date(timeIntervalSince1970: 10))
        agent.turns[0].comments = [typed(comment), typed(reverted)]
        agent.begin(turn: "something else entirely", at: Date(timeIntervalSince1970: 20))
        #expect(agent.turns[0].comments?.allSatisfy { $0.isUnsent } == true)
    }
}
