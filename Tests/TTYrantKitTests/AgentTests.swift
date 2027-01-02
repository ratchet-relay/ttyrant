import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AgentTests {
    private func event(_ json: String, pane: String = "pane-1") throws -> AgentEvent {
        try #require(AgentEvent(message: Data("\(pane)\n\(json)".utf8)))
    }

    /// The status bar's time counts from the conversation: a `/clear` or a
    /// resume begins it again, a compaction does not.
    @Test func aClearStartsTheConversationsClockAndACompactionDoesNot() throws {
        var roster = AgentRoster()
        let start = Date(timeIntervalSince1970: 1000)
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#), at: start)
        #expect(roster["pane-1"]?.sessionStarted == nil)

        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s1"}"#), at: start)
        #expect(roster["pane-1"]?.sessionStarted == start)

        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"compact","session_id":"s1"}"#), at: start + 60)
        #expect(roster["pane-1"]?.sessionStarted == start)

        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"clear","session_id":"s1"}"#), at: start + 120)
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s2"}"#), at: start + 120)
        #expect(roster["pane-1"]?.sessionStarted == start + 120)

        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"resume","session_id":"s1"}"#), at: start + 180)
        #expect(roster["pane-1"]?.sessionStarted == start + 180)
    }

    @Test func readsWhatAHookWasGiven() throws {
        let event = try event(
            #"""
            {"hook_event_name":"PreToolUse","session_id":"s1","cwd":"/work/app","permission_mode":"auto",
             "tool_name":"Bash","tool_input":{"command":"swift test\nsecond line"},
             "model":{"id":"claude-x","display_name":"X"},"context_window":{"used_percentage":41.5}}
            """#)
        #expect(event.paneID == "pane-1")
        #expect(event.name == "PreToolUse")
        #expect(event.sessionID == "s1")
        #expect(event.directory == "/work/app")
        #expect(event.toolName == "Bash")
        #expect(event.toolDetail == "swift test")
        #expect(event.model == "X")
        #expect(event.contextPercent == 41.5)
    }

    @Test func aMessageIsNothingUntilItsJSONIsWhole() {
        #expect(AgentEvent(message: Data("pane-1".utf8)) == nil)
        #expect(AgentEvent(message: Data("pane-1\n{\"hook_event_name\":\"St".utf8)) == nil)
        #expect(AgentEvent(message: Data("\n{\"hook_event_name\":\"Stop\"}".utf8)) == nil)
    }

    /// A subagent may work in a worktree of its own: the session has not moved.
    @Test func aSubagentsDirectoryIsNotTheSessions() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/work/app"}"#))
        for name in ["SubagentStart", "PreToolUse", "PostToolUse", "SubagentStop"] {
            roster.apply(try event(#"{"hook_event_name":"\#(name)","agent_id":"a1","tool_name":"Bash","cwd":"/work/app-a1"}"#))
            #expect(roster["pane-1"]?.directory == "/work/app", "after \(name)")
        }
        roster.apply(try event(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"/work/app-b7"}"#))
        #expect(roster["pane-1"]?.directory == "/work/app-b7")
    }

    @Test func followsASessionThroughATurn() throws {
        var roster = AgentRoster()
        let start = Date(timeIntervalSince1970: 1000)
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/work/app"}"#), at: start)
        #expect(roster["pane-1"]?.state == .idle)
        #expect(roster["pane-1"]?.title == "app")

        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit"}"#), at: start + 10)
        roster.apply(
            try event(#"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/a.swift"}}"#),
            at: start + 11)
        #expect(roster["pane-1"]?.state == .working)
        #expect(roster["pane-1"]?.since == start + 10)
        #expect(roster["pane-1"]?.toolLine == "Read: /a.swift")

        // A subagent's tools and its stop are not the session's.
        roster.apply(
            try event(#"{"hook_event_name":"PreToolUse","agent_id":"sub","tool_name":"Grep","tool_input":{"pattern":"x"}}"#),
            at: start + 12)
        roster.apply(try event(#"{"hook_event_name":"Stop","agent_id":"sub"}"#), at: start + 13)
        #expect(roster["pane-1"]?.state == .working)
        #expect(roster["pane-1"]?.toolLine == "Read: /a.swift")

        roster.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"Read"}"#), at: start + 14)
        #expect(roster["pane-1"]?.toolLine == nil)

        roster.apply(try event(#"{"hook_event_name":"Stop","last_assistant_message":"All done."}"#), at: start + 20)
        #expect(roster["pane-1"]?.state == .done)
        #expect(roster["pane-1"]?.since == start + 20)
        #expect(roster["pane-1"]?.lastMessage == "All done.")
        #expect(roster.needingAttention == ["pane-1"])
        // Looked at: still done, no longer calling.
        roster.markSeen(paneID: "pane-1")
        #expect(roster.needingAttention.isEmpty)
        #expect(roster["pane-1"]?.state == .done)

        // Sixty idle seconds later Claude says so; nothing new in that.
        roster.apply(try event(#"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#), at: start + 80)
        #expect(roster["pane-1"]?.since == start + 20)
    }

    @Test func aBlockedAgentCallsUntilAnsweredAndOutranksAnUnreadOne() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#, pane: "done"))
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#, pane: "done"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#, pane: "stuck"))
        roster.apply(
            try event(
                #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"ls"}}"#,
                pane: "stuck"))
        #expect(roster.attention == ["done": .unread, "stuck": .blocked])
        #expect(roster.attention.values.max() == .blocked)

        // Looked at: the finished turn is read, the blocked one still calls.
        roster.markSeen(paneID: "done")
        roster.markSeen(paneID: "stuck")
        #expect(roster.attention == ["stuck": .blocked])

        // Answered in the pane: it works again and calls no more.
        roster.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#, pane: "stuck"))
        #expect(roster.attention.isEmpty)
    }

    @Test func aPlanWaitsForReviewInThePaneWithNothingToApprove() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"plan it"}"#))
        var request = try event(
            #"{"hook_event_name":"PermissionRequest","tool_name":"ExitPlanMode","tool_input":{"plan":"Do it."}}"#)
        request.requestID = "r1"
        roster.apply(request)
        #expect(roster["pane-1"]?.state == .blocked)
        #expect(roster["pane-1"]?.reviewsPlan == true)
        #expect(roster["pane-1"]?.approvals.isEmpty == true)
        #expect(roster.approvals.isEmpty)

        // Approved in the pane: the plan's call ran.
        roster.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"ExitPlanMode"}"#))
        #expect(roster["pane-1"]?.state == .working)
        #expect(roster["pane-1"]?.reviewsPlan == false)
        #expect(roster["pane-1"]?.question == nil)
    }

    @Test func aClearedSessionLeftIdleDoesNotCallForTheUser() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#))
        roster.apply(try event(#"{"hook_event_name":"Stop","last_assistant_message":"Done."}"#))
        roster.markSeen(paneID: "pane-1")
        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"clear"}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear"}"#))
        #expect(roster["pane-1"]?.state == .idle)

        // A minute at the empty prompt: Claude says it is idle, and it is.
        roster.apply(try event(#"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#))
        #expect(roster["pane-1"]?.state == .idle)
        #expect(roster.needingAttention.isEmpty)
    }

    @Test func anIdlePromptEndsATurnWhoseStopNeverCame() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#))
        roster.apply(try event(#"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#))
        #expect(roster["pane-1"]?.state == .done)
        #expect(roster.needingAttention == ["pane-1"])
    }

    @Test func aPermissionRequestBlocksUntilTheSessionMovesOn() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit"}"#))
        roster.apply(
            try event(#"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"rm -rf x"}}"#))
        #expect(roster["pane-1"]?.state == .blocked)
        #expect(roster["pane-1"]?.toolLine == "Bash: rm -rf x")
        roster.apply(try event(#"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#))
        #expect(roster["pane-1"]?.state == .blocked)
        roster.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#))
        #expect(roster["pane-1"]?.state == .working)
    }

    @Test func aDenialIsKeptUntilTheNextPrompt() throws {
        var roster = AgentRoster()
        roster.apply(
            try event(#"{"hook_event_name":"PermissionDenied","tool_name":"Bash","tool_input":{"command":"sudo x"}}"#))
        #expect(roster["pane-1"]?.denied == "Bash: sudo x")
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit"}"#))
        #expect(roster["pane-1"]?.denied == nil)
    }

    @Test func aSessionEndsButAClearKeepsTheAgent() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"Stop","last_assistant_message":"Done."}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"clear"}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s2"}"#))
        #expect(roster["pane-1"]?.sessionID == "s2")
        #expect(roster["pane-1"]?.lastMessage == nil)
        #expect(roster["pane-1"]?.state == .idle)

        roster.apply(try event(#"{"hook_event_name":"Stop"}"#, pane: "pane-2"))
        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"prompt_input_exit"}"#))
        #expect(roster.agents.map(\.paneID) == ["pane-2"])
    }

    @Test func keepsThePromptTheToolsAndTheSubagents() throws {
        var roster = AgentRoster()
        let start = Date(timeIntervalSince1970: 1000)
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"fix the build"}"#), at: start)
        roster.apply(
            try event(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"make"}}"#), at: start + 1)
        roster.apply(try event(#"{"hook_event_name":"PostToolUseFailure","tool_name":"Bash"}"#), at: start + 2)
        roster.apply(
            try event(#"{"hook_event_name":"SubagentStart","agent_id":"sub","agent_type":"Explore"}"#), at: start + 3)
        roster.apply(
            try event(#"{"hook_event_name":"PreToolUse","agent_id":"sub","tool_name":"Grep","tool_input":{"pattern":"x"}}"#),
            at: start + 4)
        var agent = try #require(roster["pane-1"])
        #expect(agent.prompt == "fix the build")
        #expect(agent.recentTools.map(\.line) == ["Bash: make", "Grep: x"])
        #expect(agent.recentTools.map(\.failed) == [true, false])
        #expect(agent.recentTools.map(\.isSubagent) == [false, true])
        #expect(agent.subagents.map(\.type) == ["Explore"])

        roster.apply(try event(#"{"hook_event_name":"SubagentStop","agent_id":"sub"}"#), at: start + 5)
        #expect(roster["pane-1"]?.subagents.isEmpty == true)

        // Only the latest calls are kept.
        for _ in 0..<60 {
            roster.apply(try event(#"{"hook_event_name":"PreToolUse","tool_name":"Read"}"#), at: start + 6)
        }
        agent = try #require(roster["pane-1"])
        #expect(agent.recentTools.count == Agent.toolHistory)
        #expect(Set(agent.recentTools.map(\.id)).count == Agent.toolHistory)
    }

    /// The whole path: Claude's settings name the hook script, the script
    /// sends its input to the socket, the listener hands over an event.
    @Test func theHookScriptReportsToTheListener() async throws {
        // A socket's path is short; the temporary directory's is not.
        let root = URL(fileURLWithPath: "/tmp/ttyrant-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let integration = ShellIntegration(root: root)
        try integration.install()

        let settings = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: integration.claudeSettings)) as? [String: Any])
        let hooks = try #require(settings["hooks"] as? [String: [[String: [[String: Any]]]]])
        #expect(Set(hooks.keys) == Set(ShellIntegration.agentEvents))
        let command = try #require(hooks["Stop"]?.first?["hooks"]?.first?["command"] as? String)

        func run(pane: String?, input: String) throws -> String {
            let process = Process()
            let output = Pipe()
            let stdin = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = pane.map { ["TTYRANT_PANE_ID": $0, "PATH": "/usr/bin:/bin"] } ?? ["PATH": "/usr/bin:/bin"]
            process.standardInput = stdin
            process.standardOutput = output
            process.standardError = output
            try process.run()
            try stdin.giveInput(input)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self)
        }
        let json = #"{"hook_event_name":"Stop","last_assistant_message":"Hi.","session_id":"s1"}"#

        // Nobody listening: nothing happens, and quickly.
        #expect(try run(pane: "pane-1", input: json) == "")

        let (events, continuation) = AsyncStream.makeStream(of: AgentEvent.self)
        let listener = try AgentListener(path: integration.agentSocket.path) { event, reply in
            // A permission request is answered: allowed for a Bash call, left
            // to Claude's own prompt for anything else.
            reply?.send(event.toolName == "Bash" ? AgentReply.allow : nil)
            continuation.yield(event)
        }
        defer { listener.stop() }

        // Not a pane of ours: nothing is sent.
        #expect(try run(pane: nil, input: json) == "")
        #expect(try run(pane: "pane-1", input: json) == "")
        var iterator = events.makeAsyncIterator()
        let event = try #require(await iterator.next())
        #expect(event.paneID == "pane-1")
        #expect(event.name == "Stop")
        #expect(event.lastMessage == "Hi.")

        // The hook for a permission request waits, and prints the answer.
        let ask = try #require(hooks["PermissionRequest"]?.first?["hooks"]?.first?["command"] as? String)
        #expect(ask.hasSuffix(" ask"))
        func asked(_ tool: String) throws -> String {
            let process = Process()
            let (output, stdin) = (Pipe(), Pipe())
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", ask]
            process.environment = ["TTYRANT_PANE_ID": "pane-1", "PATH": "/usr/bin:/bin"]
            process.standardInput = stdin
            process.standardOutput = output
            try process.run()
            let request = #"{"hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":{"command":"ls"}}"#
            try stdin.giveInput(request)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        #expect(try asked("Bash") == AgentReply.allow + "\n")
        let request = try #require(await iterator.next())
        #expect(request.name == "PermissionRequest")
        #expect(request.requestID != nil)
        #expect(try asked("Write") == "")
    }

    /// The hook that waits for news: what it is answered goes to standard
    /// error with exit code 2, which is what wakes Claude.
    @Test func theHookThatWaitsWakesClaudeOnlyWithNews() async throws {
        let root = URL(fileURLWithPath: "/tmp/ttyrant-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let integration = ShellIntegration(root: root)
        try integration.install()
        let (events, continuation) = AsyncStream.makeStream(of: AgentEvent.self)
        let listener = try AgentListener(path: integration.agentSocket.path) { event, reply in
            reply?.send(event.sessionID == "told" ? "It was merged." : nil)
            continuation.yield(event)
        }
        defer { listener.stop() }

        func run(session: String, headless: Bool = false) throws -> (status: Int32, said: String) {
            let process = Process()
            let (errors, stdin) = (Pipe(), Pipe())
            process.executableURL = integration.shimDirectory.appendingPathComponent("ttyrant-hook")
            process.arguments = ["news"]
            process.environment = ["TTYRANT_PANE_ID": "pane-1", "PATH": "/usr/bin:/bin"]
            if headless { process.environment?["TTYRANT_HEADLESS"] = "1" }
            process.standardInput = stdin
            process.standardError = errors
            try process.run()
            try stdin.giveInput(headless ? "" : #"{"hook_event_name":"Stop","session_id":"\#(session)"}"#)
            let data = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        #expect(try run(session: "told") == (2, "It was merged.\n"))
        var iterator = events.makeAsyncIterator()
        let event = try #require(await iterator.next())
        #expect(event.name == AgentEvent.newsWait)
        #expect(event.paneID == "pane-1")
        #expect(event.requestID == nil)
        #expect(try run(session: "hung up on") == (0, ""))
        // `claude -p` would not exit while it waits.
        #expect(try run(session: "told", headless: true) == (0, ""))
    }

    @Test func aQuestionIsShownWithNothingToAllowOrDeny() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#))
        var request = try event(
            #"""
            {"hook_event_name":"PermissionRequest","tool_name":"AskUserQuestion","tool_input":{"questions":[
             {"question":"Which database?","header":"DB","options":[{"label":"Postgres"},{"label":"SQLite"}]}]}}
            """#)
        request.requestID = "q1"
        roster.apply(request)
        #expect(roster["pane-1"]?.question == "Which database?")
        #expect(roster["pane-1"]?.approvals.isEmpty == true)
        // Nothing waits on TTYrant's answer: the hook is hung up on.
        #expect(roster.approvals.isEmpty)
        #expect(roster["pane-1"]?.state == .blocked)

        roster.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"AskUserQuestion"}"#))
        #expect(roster["pane-1"]?.question == nil)
        #expect(roster["pane-1"]?.state == .working)
    }

    @Test func keepsARequestUntilItIsAnsweredOrTheSessionMovesOn() throws {
        var roster = AgentRoster()
        func ask(_ id: String, _ command: String) throws {
            var request = try event(
                #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"\#(command)"}}"#)
            request.requestID = id
            roster.apply(request)
        }
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#))
        try ask("r1", "make")
        try ask("r2", "rm x")
        #expect(roster["pane-1"]?.approvals.map(\.line) == ["Bash: make", "Bash: rm x"])
        #expect(roster["pane-1"]?.state == .blocked)

        // The first ran, so it was answered in the pane; the second still waits.
        roster.apply(
            try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"make"}}"#))
        #expect(roster.approvals == ["r2"])
        #expect(roster["pane-1"]?.state == .blocked)

        // Answered from outside: the agent is at work again.
        roster.resolve(approval: "r2")
        #expect(roster.approvals.isEmpty)
        #expect(roster["pane-1"]?.state == .working)
        #expect(roster["pane-1"]?.needsAttention == false)

        // The end of the turn drops whatever was never answered.
        try ask("r3", "ls")
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        #expect(roster.approvals.isEmpty)

        // A request with no id has no hook waiting: nothing to answer.
        roster.apply(
            try event(#"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"ls"}}"#))
        #expect(roster.approvals.isEmpty)
        #expect(roster["pane-1"]?.state == .blocked)
    }

    private func approval(_ tool: String, _ input: [String: Any]) throws -> Agent.Approval {
        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PermissionRequest", "tool_name": tool, "tool_input": input,
        ])
        var request = try #require(AgentEvent(paneID: "pane-1", payload: payload))
        request.requestID = "r"
        var roster = AgentRoster()
        roster.apply(request)
        return try #require(roster["pane-1"]?.approvals.first)
    }

    @Test func aRequestKeepsAllThatItsFirstLineLeavesOut() throws {
        let lines = try approval("Bash", ["command": "echo ok\ntouch hidden", "description": "Say ok"])
        #expect(lines.line == "Bash: echo ok …")
        #expect(lines.whole == "Bash: echo ok\ntouch hidden")
        #expect(lines.wholeLine == nil)

        let long = "echo " + String(repeating: "x", count: 300) + "; touch hidden"
        let cut = try approval("Bash", ["command": long])
        #expect(cut.line.hasSuffix("x …"))
        #expect(cut.wholeLine == "Bash: \(long)")

        let short = try approval("Bash", ["command": "make\n", "description": "Build", "timeout": 5])
        #expect(short.line == "Bash: make" && short.wholeLine == "Bash: make")
        let bare = try approval("mcp__ci__deploy", [:])
        #expect(bare.line == "mcp__ci__deploy" && bare.wholeLine == "mcp__ci__deploy")
    }

    @Test func aRequestNamesTheInputThatItsLineDoesNotSay() throws {
        let unboxed = try approval("Bash", ["command": "make", "dangerouslyDisableSandbox": true])
        #expect(unboxed.whole == "Bash: make\ndangerouslyDisableSandbox: true")
        let tool = try approval("mcp__db__run", ["description": "Count rows", "sql": "DROP TABLE a", "args": ["force": 1]])
        #expect(tool.whole == "mcp__db__run: Count rows\nargs: {\"force\":1}\nsql: DROP TABLE a")
        #expect(tool.wholeLine == nil)
        // The tool's name says that the file's text changes.
        let edit = try approval("Edit", ["file_path": "/a", "old_string": "x", "new_string": "y"])
        #expect(edit.wholeLine == "Edit: /a")
    }

    @Test func aRequestShowsCharactersThatHideOthers() throws {
        let hidden = try approval("Bash", ["command": "echo a\u{202E}b\u{200B}\u{1B}[8m\r"])
        #expect(hidden.whole == #"Bash: echo a\u{202E}b\u{200B}\u{1B}[8m"#)
    }

    @Test(arguments: ["3164", "115F", "1160", "FFA0", "34F", "FE0F", "E0100", "2800", "200B", "A0", "3000"])
    func aRequestShowsWhatDrawsNothingAtItsEnd(code: String) throws {
        let scalar = try #require(UInt32(code, radix: 16).flatMap(Unicode.Scalar.init))
        #expect(try approval("Bash", ["command": "./make\(scalar)"]).whole == "Bash: ./make\\u{\(code)}")
    }

    @Test func aLineOfOneArgumentDoesNotPassForAnother() throws {
        let named = try approval("mcp__a__b", ["text": "hi\nconfirm: false", "zone": "a"])
        #expect(named.whole?.split(separator: "\n") == [#"mcp__a__b: text: "hi\nconfirm: false""#, "zone: a"])
        let main = try approval("mcp__a__b", ["query": "hi\ndry_run: true", "zone": "a"])
        #expect(main.whole?.split(separator: "\n") == [#"mcp__a__b: query: "hi\ndry_run: true""#, "zone: a"])
    }

    @Test func aRequestTooLongToShowIsNotCut() throws {
        let long = try approval("Bash", ["command": "echo ok\n" + String(repeating: "x", count: 20_000)])
        #expect(long.whole == nil && long.wholeLine == nil)
        #expect(long.line == "Bash: echo ok …")
    }

    /// Of two that begin alike, the one that ran is the one that is answered.
    @Test func aCallThatRanAnswersItsOwnRequest() throws {
        var roster = AgentRoster()
        for (id, rest) in [("r1", "a"), ("r2", "b")] {
            var request = try event(
                #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"cd x\n\#(rest)"}}"#)
            request.requestID = id
            roster.apply(request)
        }
        roster.apply(try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"cd x\nb"}}"#))
        #expect(roster.approvals == ["r1"])
    }

    @Test func stepsThroughTheAgentsAroundTheEnds() throws {
        var roster = AgentRoster()
        for pane in ["a", "b", "c"] {
            roster.apply(try event(#"{"hook_event_name":"SessionStart","cwd":"/work"}"#, pane: pane))
        }
        #expect(roster.neighbor(of: "a", offset: 1)?.paneID == "b")
        #expect(roster.neighbor(of: "c", offset: 1)?.paneID == "a")
        #expect(roster.neighbor(of: "a", offset: -1)?.paneID == "c")
        // A pane with no agent starts from the near end.
        #expect(roster.neighbor(of: "shell", offset: 1)?.paneID == "a")
        #expect(roster.neighbor(of: nil, offset: -1)?.paneID == "c")
        roster.remove(paneID: "b")
        roster.remove(paneID: "c")
        #expect(roster.neighbor(of: "a", offset: 1) == nil)
    }

    @Test func findsTheNextAgentThatNeedsTheUser() throws {
        var roster = AgentRoster()
        for pane in ["a", "b", "c", "d"] {
            roster.apply(try event(#"{"hook_event_name":"SessionStart","cwd":"/work"}"#, pane: pane))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#, pane: pane))
        }
        #expect(roster.nextWaiting(after: "a") == nil)
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#, pane: "a"))
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#, pane: "c"))
        #expect(roster.nextWaiting(after: "a")?.paneID == "c")
        #expect(roster.nextWaiting(after: "c")?.paneID == "a")
        #expect(roster.nextWaiting(after: "shell")?.paneID == "a")
        // Seen ones no longer call, but one blocked on an answer still counts.
        roster.markSeen(paneID: "a")
        roster.markSeen(paneID: "c")
        #expect(roster.nextWaiting(after: "d") == nil)
        roster.apply(try event(#"{"hook_event_name":"PermissionRequest","tool_name":"Bash"}"#, pane: "b"))
        roster.markSeen(paneID: "b")
        #expect(roster.nextWaiting(after: "d")?.paneID == "b")
        #expect(roster.nextWaiting(after: "b") == nil)
    }
}
