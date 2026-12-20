import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PullRequestTests {
    @Test func readsWhatTheToolPrints() throws {
        let json = """
            {"isDraft":false,"number":19,"reviewDecision":"APPROVED","state":"OPEN",
             "statusCheckRollup":[
               {"__typename":"CheckRun","conclusion":"SUCCESS","name":"build","status":"COMPLETED"},
               {"__typename":"StatusContext","context":"lint","state":"SUCCESS"}],
             "title":"Hold a lost copy","url":"https://github.com/o/r/pull/19"}
            """
        let pull = try #require(PullRequest(json: Data(json.utf8)))
        #expect(pull.number == 19)
        #expect(pull.title == "Hold a lost copy")
        #expect(pull.url == "https://github.com/o/r/pull/19")
        #expect(pull.state == .open)
        #expect(!pull.isDraft)
        #expect(pull.review == "APPROVED")
        #expect(pull.checks == .passing)

        // No checks and no review asked for; nothing that is not a pull request.
        let bare = try #require(PullRequest(json: Data(#"{"number":4,"state":"MERGED","url":"u","reviewDecision":""}"#.utf8)))
        #expect(bare.state == .merged)
        #expect(bare.checks == nil)
        #expect(bare.review == nil)
        #expect(PullRequest(json: Data("no pull requests found".utf8)) == nil)
        #expect(PullRequest(json: Data(#"{"number":4,"state":"ODD","url":"u"}"#.utf8)) == nil)
    }

    @Test func oneFailedCheckFailsThemAllAndOneUnfinishedKeepsThemRunning() {
        let passed: [String: Any] = ["conclusion": "SUCCESS", "status": "COMPLETED"]
        let skipped: [String: Any] = ["conclusion": "SKIPPED", "status": "COMPLETED"]
        let going: [String: Any] = ["conclusion": "", "status": "IN_PROGRESS"]
        let pending: [String: Any] = ["state": "PENDING"]
        let failed: [String: Any] = ["conclusion": "FAILURE", "status": "COMPLETED"]
        #expect(PullRequest.checks([]) == nil)
        #expect(PullRequest.checks([passed, skipped]) == .passing)
        #expect(PullRequest.checks([passed, going]) == .running)
        #expect(PullRequest.checks([pending]) == .running)
        #expect(PullRequest.checks([going, failed, passed]) == .failing)
    }

    @Test func aBranchIsMeasuredAgainstTheRemotesDefault() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let repo = made.appendingPathComponent("repo").path
        let remote = made.appendingPathComponent("remote.git").path
        let identity = ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
        func git(_ arguments: [String], in directory: String) throws {
            try #require(Git.run(identity + arguments, in: directory) != nil, "git \(arguments.joined(separator: " "))")
        }
        func commit(_ text: String, _ file: String) throws {
            try Data(text.utf8).write(to: URL(fileURLWithPath: repo).appendingPathComponent(file))
            try git(["add", file], in: repo)
            try git(["commit", "--quiet", "-m", file], in: repo)
        }
        try git(["init", "--quiet", "--initial-branch=trunk", repo], in: made.path)
        try commit("one\ntwo\n", "a.txt")
        // No remote: nothing to measure against.
        #expect(BranchProgress.load(in: repo) == nil)

        try git(["init", "--quiet", "--bare", remote], in: made.path)
        try git(["remote", "add", "origin", remote], in: repo)
        try git(["push", "--quiet", "-u", "origin", "trunk"], in: repo)
        try git(["remote", "set-head", "origin", "trunk"], in: repo)
        #expect(BranchProgress.load(in: repo) == nil)

        try git(["checkout", "--quiet", "-b", "feature/3-more"], in: repo)
        try commit("one\n", "a.txt")
        try commit("new\nlines\nhere\n", "b.txt")
        #expect(BranchProgress.load(in: repo) == BranchProgress(base: "origin/trunk", commits: 2, added: 3, deleted: 1))
    }
}
