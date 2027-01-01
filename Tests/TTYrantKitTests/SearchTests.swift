import Foundation
import Testing
@testable import TTYrantKit

@Suite struct SearchTests {
    @Test func aPhraseIsFoundByTheOptionsOfAFindBar() {
        func found(_ phrase: String, _ text: String, _ options: SearchQuery.Options) -> [String] {
            let query = SearchQuery(phrase: phrase, options: options)
            let ranges = query.ranges(in: text)
            #expect(query.isIn(text) == !ranges.isEmpty)
            return ranges.map { String(text[$0]) }
        }
        #expect(found("a.b", "A.b axb", .init()) == ["A.b"])
        #expect(found("a.b", "A.b a.b axb", .init(isCaseSensitive: true)) == ["a.b"])
        #expect(found("a.b", "A.b axb", .init(isRegex: true)) == ["A.b", "axb"])
        #expect(found("^b+$", "a\nbb\nbc", .init(isRegex: true)) == ["bb"])
        #expect(found("cat", "cat cats (cat) my_cat\ncat\n", .init(isWholeWord: true)).count == 3)
        // Not a pattern yet, or one that matches nothing at all.
        #expect(found("a(", "a(", .init(isRegex: true)).isEmpty)
        #expect(found("x*", "abc", .init(isRegex: true)).isEmpty)
        #expect(SearchQuery(phrase: "b", options: .init(isCaseSensitive: true)).best(of: ["B", "b"]) == 1)
    }

    /// One that would take ages stops.
    @Test func aSlowPatternIsGivenUp() {
        let started = Date()
        let query = SearchQuery(phrase: "(a|aa)+$", options: .init(isRegex: true))
        #expect(!query.isIn(String(repeating: "a", count: 60) + "b"))
        #expect(Date().timeIntervalSince(started) < 5)
    }

    private func turn(_ prompt: String, message: String? = nil, files: [String] = []) -> Agent.Turn {
        var turn = Agent.Turn(id: 1, prompt: prompt, sessionID: "s", started: Date(timeIntervalSince1970: 1))
        turn.message = message
        var part = Agent.Turn.Part(root: "/r", before: "a")
        part.files = files.map { GitSnapshot.File(path: $0, added: 1, deleted: 0) }
        turn.snapshots = [part]
        turn.touched = ["/r"]
        return turn
    }

    /// As the GitHub plugin's manifest has it.
    private func pullURLs(_ text: String) -> [String] {
        text.matches(of: /https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/pull\/[0-9]+/).map { String($0.output) }
    }

    private let pull = SessionRecord.Pull(url: "https://github.com/o/r/pull/166", title: "Search it all")

    @Test func aSessionThatOnlyWorkedOnAPullRequestIsNotItsOpener() {
        func opener(_ opened: Bool?) -> Bool? {
            SessionRecord(title: "a", pulls: [.init(url: pull.url, title: nil, opened: opened)])
                .opener(of: "https://github.com/O/R/pull/166")
        }
        #expect(opener(true) == true)
        #expect(opener(nil) == false)
        #expect(opener(false) == nil)
        #expect(SessionRecord(title: "a").opener(of: pull.url) == nil)
    }

    @Test func aQueryNamesAPullRequestByNumberOrURL() {
        for text in ["166", " PR 166 ", "pr166", "pull request 166"] {
            #expect(SearchQuery(text).pullRequestNumber == 166, "\(text)")
        }
        #expect(SearchQuery("fix 166").pullRequestNumber == nil)
        #expect(SearchQuery("166a").pullRequestNumber == nil)
        for text in ["https://github.com/O/r/pull/166/files", "github.com/o/r/pull/166"] {
            #expect(SearchQuery(text, pullURLs: pullURLs).pullRequestURL == "https://github.com/o/r/pull/166", "\(text)")
        }
        #expect(SearchQuery("  ").isEmpty)
    }

    @Test func aLineOfOutputHoldsEveryWord() {
        let line = "  error: no such module 'Foo' (error 7)"
        #expect(SearchQuery("ERROR").match(line: line) == 2..<7)
        // The words as typed, when they are there; else the first of them.
        #expect(SearchQuery("such module").match(line: line) == 12..<23)
        #expect(SearchQuery("module error").match(line: line) == 17..<23)
        #expect(SearchQuery("module bar").match(line: line) == nil)
        #expect(SearchQuery("").match(line: line) == nil)
        // Counted in characters, not in bytes.
        #expect(SearchQuery("ok").match(line: "界é👩‍👧 ok") == 4..<6)
        let long = String(repeating: "x", count: 100) + " needle " + String(repeating: "y", count: 300)
        let shown = SearchQuery.excerpt(of: long, around: 101..<107)
        #expect(shown.hasPrefix("…xxx") && shown.contains("needle") && shown.count == 201)
        #expect(SearchQuery.excerpt(of: line, around: 2..<7) == line.trimmingCharacters(in: .whitespaces))
    }

    @Test func aDatabaseObjectIsFoundByItsOwnName() throws {
        func score(_ text: String, _ name: String = "orders") -> SearchScore? {
            SearchQuery(text).score(object: name, in: ["shop", "app", "Staging"])
        }
        #expect(score("ORDERS")?.closeness == 3)
        #expect(score("ord")?.closeness == 2)
        #expect(score("orders staging") != nil)
        #expect(score("orders live") == nil)
        // What it is in does not find it alone.
        #expect(score("staging") == nil)
        #expect(score("shop app") == nil)
        #expect(score("shop.orders")?.closeness == 3)
        #expect(score("shop.")?.closeness == 2)
        #expect(score("app.orders") == nil)
        #expect(SearchQuery("orders").score(object: "orders", in: [])?.closeness == 3)
    }

    @Test func theVeryPullRequestOutranksNamesAndTexts() throws {
        let asked = SessionRecord(title: "a", pulls: [pull])
        let named = SessionRecord(title: "Look at 166")
        let said = SessionRecord(title: "b", turns: [turn("see 166")])
        let query = SearchQuery("166")
        let first = try #require(asked.matchNames(query))
        let second = try #require(named.matchNames(query))
        let third = try #require(said.matchTexts(query))
        #expect(said.matchNames(query) == nil)
        #expect(first.score > second.score)
        #expect(second.score > third.score)
        #expect(first.detail == "PR 166 in r · Search it all")
    }

    @Test func aPullRequestIsNotFoundByAnotherThatBeginsTheSame() {
        let record = SessionRecord(title: "a", pulls: [pull], turns: [turn("see https://github.com/o/r/pull/166")])
        #expect(record.matchNames(SearchQuery("https://github.com/o/r/pull/16", pullURLs: pullURLs)) == nil)
        #expect(record.matchTexts(SearchQuery("https://github.com/o/r/pull/16", pullURLs: pullURLs)) == nil)
        #expect(record.matchNames(SearchQuery("https://github.com/x/r/pull/166", pullURLs: pullURLs)) == nil)
        #expect(record.matchNames(SearchQuery("https://github.com/o/r/pull/166", pullURLs: pullURLs))?.score.rank == .pullRequest)
        #expect(record.matchNames(SearchQuery("16"))?.score.rank == .name)
    }

    @Test func namesMatchOnEveryWordAndSayWhichNameDid() {
        let record = SessionRecord(title: "Spotlight", branches: ["feature/panel"], directory: "/p/tty-1", pulls: [pull])
        #expect(record.matchNames(SearchQuery("SPOT"))?.detail == nil)
        #expect(record.matchNames(SearchQuery("spot panel"))?.detail == "feature/panel")
        #expect(record.matchNames(SearchQuery("tty-1"))?.detail == "tty-1")
        #expect(record.matchNames(SearchQuery("search it"))?.detail == "PR 166 in r · Search it all")
        #expect(record.matchNames(SearchQuery("spot missing")) == nil)
        #expect(SearchQuery("spotlight").score(names: ["Spotlight"])! > SearchQuery("spot").score(names: ["Spotlight"])!)
        #expect(SearchQuery("spot").score(names: ["Spotlight"])! > SearchQuery("light").score(names: ["Spotlight"])!)
    }

    @Test func textsMatchPromptsMessagesAndFiles() {
        let record = SessionRecord(
            title: "Spotlight",
            turns: [turn("first line\nmake the popover go", message: "Done with the Widget.", files: ["Sources/Tab.swift"])])
        #expect(record.matchTexts(SearchQuery("POPOVER"))?.detail == "make the popover go")
        #expect(record.matchTexts(SearchQuery("widget"))?.detail == "Claude: Done with the Widget.")
        #expect(record.matchTexts(SearchQuery("tab.swift"))?.detail == "Changed Sources/Tab.swift")
        // Words in different texts, and one in the title.
        #expect(record.matchTexts(SearchQuery("spotlight popover widget")) != nil)
        #expect(record.matchTexts(SearchQuery("popover nowhere")) == nil)
    }

    @Test func aSavedSessionIsNamedByItsFirstPromptWithoutAName() {
        var saved = TurnArchive(sessionID: "s", transcriptPath: nil, turns: [turn("one\ntwo")], pullRequests: [pull.url])
        #expect(SessionRecord(saved).title == "one")
        // Found by that title, it is found in the turn that asked it.
        #expect(SessionRecord(saved).matchNames(SearchQuery("one"))?.turn == saved.turns[0].id)
        #expect(SessionRecord(saved).matchNames(SearchQuery("166"))?.turn == nil)
        saved.name = "Named"
        saved.pullRequestTitles = [pull.url: "Search it all"]
        #expect(SessionRecord(saved).title == "Named")
        #expect(SessionRecord(saved).matchNames(SearchQuery("named"))?.turn == nil)
        #expect(SessionRecord(saved).pulls == [pull])
    }

    @Test func aSessionsDetailsStayWithItAfterAClearAndAreRestored() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s0"}"#))
        roster.note(TranscriptUsage(model: nil, tokens: 0, sessionName: "Zero"), paneID: "p")
        roster.note(pullRequests: [pull.url], paneID: "p")
        roster.note(branches: ["b"], pullRequestTitles: [pull.url: "Search it all"], paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s1"}"#))
        let agent = try #require(roster["p"])
        #expect(agent.sessionDetails["s0"]?.name == "Zero")
        #expect(agent.sessionDetails["s1"] == nil)
        // With no turns left, the earlier session is not the pane's to show.
        #expect(agent.heldSessions == ["s1"])
        #expect(SessionRecord(agent).matchNames(SearchQuery("166")) == nil)
        var holding = agent
        holding.turns = [turn("zero")]
        holding.turns[0].sessionID = "s0"
        #expect(holding.heldSessions == ["s0", "s1"])
        #expect(SessionRecord(holding).matchNames(SearchQuery("166"))?.detail == "Worked on PR 166 in r · Search it all")

        var other = AgentRoster()
        other.apply(try event(#"{"hook_event_name":"SessionStart","source":"resume","session_id":"s0"}"#))
        other.restore(
            TurnArchive(sessionID: "s0", transcriptPath: nil, turns: [], name: "Zero", branches: ["b"], pullRequestTitles: ["u": "t"]),
            paneID: "p")
        #expect(other["p"]?.sessionDetails["s0"] == agent.sessionDetails["s0"].map {
            var details = $0
            details.pullRequestTitles = ["u": "t"]
            details.openedPullRequests = [:]
            return details
        })
    }

    /// Remove is permanent, Clear is searchable.
    @Test func aPastSessionIsNotFoundByARemovedPullRequest() {
        var saved = TurnArchive(
            sessionID: "s", transcriptPath: nil, turns: [], pullRequests: [pull.url], pullRequestTitles: [pull.url: "Search it all"])
        for text in ["166", pull.url, "search it"] {
            saved.removedPullRequests = nil
            #expect(SessionRecord(saved).matchNames(SearchQuery(text, pullURLs: pullURLs)) != nil, "\(text)")
            saved.removedPullRequests = [pull.url]
            #expect(SessionRecord(saved).matchNames(SearchQuery(text, pullURLs: pullURLs)) == nil, "\(text)")
        }
    }

    @Test func theSessionThatOpenedThePullRequestComesFirst() throws {
        func match(_ opened: Bool?) throws -> SessionRecord.Match {
            let pull = SessionRecord.Pull(url: pull.url, title: "Search it all", opened: opened)
            return try #require(SessionRecord(title: "a", pulls: [pull]).matchNames(SearchQuery("166")))
        }
        #expect(try match(true).score > match(nil).score)
        #expect(try match(nil).score > match(false).score)
        #expect(try match(true).detail == "Opened PR 166 in r · Search it all")
        #expect(try match(false).detail == "Worked on PR 166 in r · Search it all")
        // The app's own words are not searched.
        let opened = SessionRecord(title: "a", pulls: [SessionRecord.Pull(url: pull.url, title: nil, opened: true)])
        #expect(opened.matchNames(SearchQuery("opened")) == nil)
        // The same number elsewhere: the one it opened is the one shown.
        let two = SessionRecord(title: "a", pulls: opened.pulls + [.init(url: "https://github.com/o/x/pull/166", title: nil, opened: false)])
        #expect(two.matchNames(SearchQuery("166"))?.detail == "Opened PR 166 in r")
    }

    @Test func aRunningSessionComesBeforeThePastOneThatOpenedThePullRequest() throws {
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        func match(_ record: SessionRecord, _ text: String = "166") -> SessionRecord.Match? { record.matchNames(SearchQuery(text)) }
        func ticket(_ reason: AgentTicket.Reason) -> AgentTicket {
            AgentTicket(
                plugin: "p", ticket: "1", key: "KEY-1", title: "T", url: "https://example.com/1", status: "Open",
                progress: .toDo, reason: reason)
        }
        var saved = TurnArchive(
            sessionID: "old", transcriptPath: nil, turns: [], pullRequests: [pull.url], openedPullRequests: [pull.url: true])
        saved.tickets = [ticket(.branch)]
        let past = SessionRecord(saved)
        let opener = try #require(match(past))

        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"new"}"#))
        func agent() throws -> Agent { try #require(roster["p"]) }
        #expect(match(SessionRecord(try agent())) == nil)
        // Nothing pushed yet: it is only on the branch.
        let onBranch = try #require(match(SessionRecord(try agent(), branchPull: pull.url, titles: [pull.url: "Search it all"])))
        #expect(onBranch.score > opener.score)
        #expect(onBranch.detail == "On the branch of PR 166 in r · Search it all")
        #expect(SessionRecord(try agent(), branchPull: pull.url).opener(of: pull.url) == nil)

        roster.note(pullRequests: [pull.url], paneID: "p")
        let worked = try #require(match(SessionRecord(try agent(), branchPull: pull.url)))
        #expect(worked.score > onBranch.score)
        #expect(worked.detail == "Worked on PR 166 in r")

        // The user says it is not the session's: its branch does not bring it back.
        roster.remove(pullRequest: pull.url, earlier: false, paneID: "p")
        #expect(match(SessionRecord(try agent(), branchPull: pull.url)) == nil)

        // A ticket it works on too, but not one it only mentions.
        let worksOn = try #require(match(past, "KEY-1"))
        roster.change(ticketsOf: "new", paneID: "p") { $0.add(ticket(.prompt)) }
        #expect(try #require(match(SessionRecord(try agent()), "KEY-1")).score < worksOn.score)
        roster.change(ticketsOf: "new", paneID: "p") { $0.add(ticket(.branch)) }
        #expect(try #require(match(SessionRecord(try agent()), "KEY-1")).score > worksOn.score)
    }

    /// The pane still holds the turns from before the `/clear`, but the work is another now.
    @Test func whatAPaneHasMovedOnFromDoesNotComeFirst() throws {
        func apply(_ name: String, _ session: String, _ rest: String, to roster: inout AgentRoster) throws {
            let json = #"{"hook_event_name":"\#(name)","session_id":"\#(session)",\#(rest)}"#
            roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
        }
        let ticket = AgentTicket(
            plugin: "p", ticket: "1", key: "KEY-1", title: "T", url: "https://example.com/1", status: "Open",
            progress: .toDo, reason: .branch)
        var saved = TurnArchive(
            sessionID: "past", transcriptPath: nil, turns: [], pullRequests: [pull.url], openedPullRequests: [pull.url: true])
        saved.tickets = [ticket]
        let past = SessionRecord(saved)

        var roster = AgentRoster()
        try apply("SessionStart", "a", #""source":"startup""#, to: &roster)
        try apply("UserPromptSubmit", "a", #""prompt":"go""#, to: &roster)
        roster.note(pullRequests: [pull.url], paneID: "p")
        roster.change(ticketsOf: "a", paneID: "p") { $0.add(ticket) }
        func score(_ text: String, branchPull: String? = nil) throws -> SearchScore {
            let agent = try #require(roster["p"])
            return try #require(SessionRecord(agent, branchPull: branchPull).matchNames(SearchQuery(text))).score
        }
        func pastScore(_ text: String) throws -> SearchScore { try #require(past.matchNames(SearchQuery(text))).score }
        #expect(try score("166") > pastScore("166") && score("KEY-1") > pastScore("KEY-1"))

        try apply("SessionStart", "b", #""source":"clear""#, to: &roster)
        #expect(try score("166") < pastScore("166"))
        #expect(try score("KEY-1") == pastScore("KEY-1"))
        // Still on its branch, it goes on with it.
        #expect(try score("166", branchPull: pull.url) > pastScore("166"))

        // The same number elsewhere: the one it is at work on now is the one shown.
        roster.note(opened: [pull.url], session: "a", turn: nil, paneID: "p")
        roster.note(pullRequests: ["https://github.com/o/x/pull/166"], paneID: "p")
        let match = SessionRecord(try #require(roster["p"])).matchNames(SearchQuery("166"))
        #expect(match?.detail == "Worked on PR 166 in x")
    }

    @Test func aRemovedPullRequestStaysAwayAfterAClear() throws {
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"a"}"#))
        roster.note(pullRequests: [pull.url], paneID: "p")
        roster.remove(pullRequest: pull.url, earlier: false, paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"b"}"#))
        #expect(SessionRecord(try #require(roster["p"]), branchPull: pull.url).matchNames(SearchQuery("166")) == nil)
    }

    /// A number can name either: neither kind goes before the other.
    @Test func aTicketWorkedOnIsAsCloseAsAnOpenedPullRequest() throws {
        let opener = SessionRecord(title: "a", pulls: [.init(url: pull.url, title: nil, opened: true)])
        var worker = SessionRecord(title: "b")
        worker.tickets = [
            AgentTicket(
                plugin: "p", ticket: "166", key: "KEY-166", title: "T", url: "https://example.com/166", status: "Open",
                progress: .toDo, reason: .branch)
        ]
        let query = SearchQuery("166")
        #expect(try #require(opener.matchNames(query)).score == #require(worker.matchNames(query)).score)
    }

    @Test func aSessionKnowsWhichPullRequestsItOpened() throws {
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        let start = try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#)
        let (mine, branch, sub, old) = (pull.url, pull.url + "1", pull.url + "2", pull.url + "3")
        var roster = AgentRoster()
        roster.apply(start)
        // The branch lookup may find it before the command has ended, and does after.
        roster.note(pullRequests: [mine, branch], paneID: "p")
        for url in [mine, sub] { roster.note(opened: [url], session: "s", turn: nil, paneID: "p") }
        roster.note(pullRequests: [mine, branch, sub, old], paneID: "p")
        #expect(roster["p"]?.sessionDetails["s"]?.openedPullRequests == [mine: true, branch: false, sub: true, old: false])

        // Saved before this was kept, then found again on its branch: not known.
        let saved = TurnArchive(sessionID: "s", transcriptPath: nil, turns: [], pullRequests: [old, mine])
        roster.restore(saved, paneID: "p")
        let expected = [mine: true, branch: false, sub: true]
        #expect(roster["p"]?.sessionDetails["s"]?.openedPullRequests == expected)
        var merged = saved
        merged.merge(
            details: .init(openedPullRequests: [mine: true, branch: false, sub: true, old: false]),
            pullRequests: [mine, branch, sub, old], transcriptPath: nil)
        #expect(merged.openedPullRequests == expected)
    }

    @Test func aTranscriptSaysWhereItsSessionStarted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("-w-my-app")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("s.jsonl")
        try Data("{\"type\":\"x\"}\n{\"cwd\":\"/elsewhere\"}\n{\"cwd\":\"/w/my.app\"}\n".utf8).write(to: file)
        #expect(TranscriptStart.directory(transcript: file.path) == "/w/my.app")
        try Data("{\"cwd\":\"/elsewhere\"}\n".utf8).write(to: file)
        #expect(TranscriptStart.directory(transcript: file.path) == "/elsewhere")
        #expect(TranscriptStart.directory(transcript: "/none.jsonl") == nil)
    }

    @Test func readingEverySavedSessionChangesNoFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try TurnArchive(
            sessionID: "s1", transcriptPath: nil, turns: [turn("one")], name: "N", branches: ["b"], pullRequestTitles: ["u": "t"]
        ).save(in: dir)
        let old = Data(#"{"version":1,"sessionID":"s2","turns":[]}"#.utf8)
        try old.write(to: dir.appendingPathComponent("s2.json"))
        try Data(#"{"version":99,"sessionID":"s3","turns":[]}"#.utf8).write(to: dir.appendingPathComponent("s3.json"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: dir.appendingPathComponent("s1.json").path)
        let all = TurnArchive.all(in: dir)
        #expect(all.map(\.sessionID) == ["s2", "s1"])
        #expect(all.last?.name == "N" && all.last?.branches == ["b"] && all.last?.pullRequestTitles == ["u": "t"])
        #expect(try Data(contentsOf: dir.appendingPathComponent("s2.json")) == old)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 3)
    }
}
