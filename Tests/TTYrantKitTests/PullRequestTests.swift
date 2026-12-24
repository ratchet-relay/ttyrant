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

    @Test func readsWhenItWasMergedOrClosed() throws {
        func ended(_ state: String, _ closedAt: String) throws -> Date? {
            let json = #"{"number":4,"state":"\#(state)","url":"u","closedAt":\#(closedAt)}"#
            return try #require(PullRequest(json: Data(json.utf8))).ended
        }
        #expect(try ended("MERGED", #""1970-01-01T01:00:00Z""#) == Date(timeIntervalSince1970: 3600))
        #expect(try ended("CLOSED", #""1970-01-01T01:00:00Z""#) == Date(timeIntervalSince1970: 3600))
        #expect(try ended("OPEN", "null") == nil)
        #expect(PullRequest.fields.split(separator: ",").contains("closedAt"))
    }

    @Test func oneFailedCheckFailsThemAllAndOneUnfinishedKeepsThemRunning() {
        let passed: [String: Any] = ["conclusion": "SUCCESS", "status": "COMPLETED"]
        let skipped: [String: Any] = ["conclusion": "SKIPPED", "status": "COMPLETED"]
        let going: [String: Any] = ["conclusion": "", "status": "IN_PROGRESS"]
        let pending: [String: Any] = ["state": "PENDING"]
        let failed: [String: Any] = ["conclusion": "FAILURE", "status": "COMPLETED"]
        #expect(PullRequest.checks([[String: Any]]()) == nil)
        #expect(PullRequest.checks([passed, skipped]) == .passing)
        #expect(PullRequest.checks([passed, going]) == .running)
        #expect(PullRequest.checks([pending]) == .running)
        #expect(PullRequest.checks([going, failed, passed]) == .failing)
    }

    private func run(_ outcome: String, at started: String?, of name: String = "label", in workflow: String = "Labels") -> [String: Any] {
        var check: [String: Any] = ["workflowName": workflow, "name": name, "conclusion": outcome]
        check["startedAt"] = started
        return check
    }

    @Test func onlyTheNewestRunOfACheckCounts() {
        let canceled = run("CANCELLED", at: "2026-12-24T20:56:37Z")
        let passed = run("SUCCESS", at: "2026-12-24T20:56:44Z")
        #expect(PullRequest.checks([canceled, passed]) == .passing)
        #expect(PullRequest.checks([passed, canceled]) == .passing)
        #expect(PullRequest.checks([run("FAILURE", at: "2026-12-24T20:56:37Z"), passed]) == .passing)

        // The newest one was canceled or failed itself.
        #expect(PullRequest.checks([passed, run("CANCELLED", at: "2026-12-24T20:57:00Z")]) == .failing)
        #expect(PullRequest.checks([passed, run("FAILURE", at: "2026-12-24T20:57:00Z")]) == .failing)

        // Another check, by its name or its workflow, is not replaced.
        #expect(PullRequest.checks([run("FAILURE", at: "2026-12-24T20:56:37Z", of: "test"), passed]) == .failing)
        #expect(PullRequest.checks([run("FAILURE", at: "2026-12-24T20:56:37Z", in: "CI"), passed]) == .failing)
    }

    @Test func aRunThatHasNotStartedIsTheNewest() {
        let failed = run("FAILURE", at: "2026-12-24T20:56:37Z")
        // `gh` prints the year 1 for a time GitHub does not have.
        for started in ["0001-01-01T00:00:00Z", "", nil] {
            #expect(PullRequest.checks([run("", at: started), failed]) == .running)
            #expect(PullRequest.checks([failed, run("", at: started)]) == .running)
        }
    }

    private func entry(_ pull: String) -> PullRequest.QueueEntry? {
        PullRequest.QueueEntry(json: Data(#"{"data":{"resource":\#(pull)}}"#.utf8))
    }

    @Test func readsAPlaceInTheMergeQueue() throws {
        let waiting = try #require(entry("""
            {"isInMergeQueue":true,"mergeQueueEntry":{"position":2,"state":"AWAITING_CHECKS",
             "headCommit":{"statusCheckRollup":{"state":"PENDING"}}}}
            """))
        #expect(waiting.position == 2)
        #expect(!waiting.isUnmergeable)
        #expect(waiting.checks == .running)

        let refused = try #require(entry("""
            {"isInMergeQueue":true,"mergeQueueEntry":{"position":1,"state":"UNMERGEABLE",
             "headCommit":{"statusCheckRollup":{"state":"FAILURE"}}}}
            """))
        #expect(refused.isUnmergeable)
        #expect(refused.checks == .failing)

        // Just joined: the queue has not made its commit yet.
        let new = try #require(entry(
            #"{"isInMergeQueue":true,"mergeQueueEntry":{"position":3,"state":"QUEUED","headCommit":null}}"#))
        #expect(new.checks == nil)

        #expect(entry(#"{"isInMergeQueue":false,"mergeQueueEntry":null}"#) == nil)
        #expect(entry("null") == nil)
        #expect(PullRequest.QueueEntry(json: Data(#"{"errors":[{"message":"no"}]}"#.utf8)) == nil)
    }

    /// Looks a pull request up with a `gh` that answers `pull` about it and
    /// runs `queue` when asked about the merge queue.
    private func find(_ pull: String, queue: String) throws -> PullRequest? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("gh")
        try "#!/bin/sh\nif [ \"$1\" = api ]; then\n\(queue)\nelse\necho '\(pull)'\nfi\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return PullRequest.find(url: "https://github.com/o/r/pull/7", with: GitHubCLI(places: [folder.path]))
    }

    @Test func onlyAnOpenPullRequestIsLookedForInTheQueue() throws {
        let queued = #"""
            [ "$2 $3 $4" = "graphql --hostname github.com" ] || exit 1
            echo '{"data":{"resource":{"isInMergeQueue":true,"mergeQueueEntry":{"position":1,"state":"QUEUED"}}}}'
            """#
        func pull(_ state: String, isDraft: Bool = false) -> String {
            #"{"number":7,"state":"\#(state)","isDraft":\#(isDraft),"url":"https://github.com/o/r/pull/7"}"#
        }
        #expect(try find(pull("OPEN"), queue: queued)?.queue?.position == 1)
        #expect(try #require(try find(pull("OPEN", isDraft: true), queue: queued)).queue == nil)
        #expect(try #require(try find(pull("MERGED"), queue: queued)).queue == nil)
        // An answer that fails takes nothing else away.
        #expect(try #require(try find(pull("OPEN"), queue: "exit 1")).queue == nil)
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
