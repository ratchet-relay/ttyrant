import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ShellIntegrationTests {
    /// A scratch directory with the scripts installed in it.
    private func installed() throws -> (ShellIntegration, URL) {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        let integration = ShellIntegration(root: scratch.appendingPathComponent("share"))
        try integration.install()
        return (integration, scratch)
    }

    private func run(_ executable: String, _ arguments: [String], environment: [String: String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Environment

    @Test func environmentPutsTheShimsFirstAndPointsZshAtOurStartupFile() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let shims = integration.shimDirectory.path
        let environment = integration.environment(
            ["PATH": "/usr/bin:\(shims):/bin", "ZDOTDIR": "/their/zsh"], shell: "/bin/zsh", paneID: "pane-1")
        #expect(environment["PATH"] == "\(shims):/usr/bin:/bin")
        #expect(environment["ZDOTDIR"] == integration.zshDirectory.path)
        #expect(environment["TTYRANT_ORIG_ZDOTDIR"] == "/their/zsh")
        #expect(environment["TTYRANT_SHELL_DIR"] == integration.root.path)
        #expect(environment["TTYRANT_PANE_ID"] == "pane-1")
    }

    @Test func otherShellsKeepTheirStartupFiles() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let environment = integration.environment(["PATH": "/bin"], shell: "/bin/ksh", paneID: "p")
        #expect(environment["ZDOTDIR"] == nil)
        #expect(environment["ENV"] == nil)
        #expect(environment["XDG_DATA_DIRS"] == nil)
        #expect(environment["PATH"] == "\(integration.shimDirectory.path):/bin")
        #expect(integration.arguments(shell: "/bin/ksh") == ["-l"])
    }

    @Test func fishFindsOurFileFirstOnItsDataDirectories() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ours = integration.fishDataDirectory.path
        let unset = integration.environment(["PATH": "/bin"], shell: "/opt/homebrew/bin/fish", paneID: "p")
        #expect(unset["XDG_DATA_DIRS"] == "\(ours):/usr/local/share:/usr/share")
        #expect(unset["TTYRANT_ORIG_XDG_DATA_DIRS"] == nil)
        let theirs = integration.environment(
            ["PATH": "/bin", "XDG_DATA_DIRS": "/their/share"], shell: "/opt/homebrew/bin/fish", paneID: "p")
        #expect(theirs["XDG_DATA_DIRS"] == "\(ours):/their/share")
        #expect(theirs["TTYRANT_ORIG_XDG_DATA_DIRS"] == "/their/share")
        #expect(integration.arguments(shell: "/opt/homebrew/bin/fish") == ["-l"])
    }

    @Test func theBashMacOSShipsGetsOurFileAsItsRcfile() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let environment = integration.environment(["PATH": "/bin", "ENV": "/their/env"], shell: "/bin/bash", paneID: "p")
        #expect(integration.arguments(shell: "/bin/bash") == ["--rcfile", integration.bashStartupFile.path])
        #expect(environment["TTYRANT_BASH_LOGIN"] == "1")
        #expect(environment["ENV"] == "/their/env")
    }

    @Test func withoutTheScriptsOnDiskEveryShellStartsAsALoginShell() {
        let integration = ShellIntegration(root: URL(fileURLWithPath: "/nonexistent/ttyrant"))
        #expect(integration.arguments(shell: "/bin/bash") == ["-l"])
    }

    @Test func withoutTheScriptsOnDiskOnlyThePaneIdIsAdded() {
        let integration = ShellIntegration(root: URL(fileURLWithPath: "/nonexistent/ttyrant"))
        let environment = integration.environment(
            ["PATH": "/bin", "TTYRANT_SHELL_DIR": "/stale", "CLAUDECODE": "1"], shell: "/bin/zsh", paneID: "p")
        #expect(environment == ["PATH": "/bin", "TTYRANT_PANE_ID": "p"])
    }

    @Test func aMissingScriptIsWrittenAgain() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let shim = integration.shimDirectory.appendingPathComponent("claude")
        try FileManager.default.removeItem(at: shim)
        #expect(!integration.isInstalled)
        try integration.restore()
        #expect(integration.isInstalled)
        #expect(FileManager.default.isExecutableFile(atPath: shim.path))
    }

    /// A shell remembers where it found a command: a claude run while the
    /// stand-in was gone must not hide it once it is back.
    @Test(arguments: ["/bin/zsh", "/bin/bash"])
    func anOpenShellFindsTheStandInAgain(shell: String) throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let real = scratch.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let shim = integration.shimDirectory.appendingPathComponent("claude")
        for (file, says) in [(real.appendingPathComponent("claude"), "real"), (shim, "stand-in")] {
            try "#!/bin/sh\necho \(says)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let environment = integration.environment(
            ["PATH": "\(real.path):/usr/bin:/bin", "HOME": scratch.path], shell: shell, paneID: "p")
        let script = """
            _ttyrant_precmd >/dev/null; mv '\(shim.path)' '\(shim.path).gone'; claude
            mv '\(shim.path).gone' '\(shim.path)'; _ttyrant_precmd >/dev/null; claude
            """
        let output = try run(
            shell, integration.arguments(shell: shell) + ["-i", "-c", script], environment: environment)
        #expect(output.hasSuffix("real\nstand-in\n"), "output was: \(output.debugDescription)")
    }

    @Test func theSessionHooksKeepOneFilePerPane() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }

        // The settings name the hook script for both events.
        let settings = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: integration.claudeSettings)) as? [String: Any])
        let hooks = try #require(settings["hooks"] as? [String: [[String: [[String: Any]]]]])
        let start = try #require(hooks["SessionStart"]?.first?["hooks"]?.first?["command"] as? String)
        let end = try #require(hooks["SessionEnd"]?.first?["hooks"]?.first?["command"] as? String)

        func run(_ command: String, pane: String?, input: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            var environment = ["PATH": "/usr/bin:/bin"]
            environment["TTYRANT_PANE_ID"] = pane
            process.environment = environment
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            pipe.fileHandleForWriting.write(Data(input.utf8))
            try pipe.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }

        let id = "62e76a14-49d1-43e7-9de3-8e026ba9a8ef"
        let transcript = scratch.appendingPathComponent("transcript.jsonl").path
        let payload = #"{"session_id":"\#(id)","transcript_path":"\#(transcript)","cwd":"/tmp/project","source":"startup"}"#
        try run(start, pane: "pane-1", input: payload)
        try run(start, pane: nil, input: payload)

        let session = try #require(integration.claudeSession(inPane: "pane-1"))
        #expect(session.id == id)
        #expect(session.directory == "/tmp/project")

        // The session is resumed from its own directory, while Claude still
        // has the conversation.
        let saved = SavedState.Pane(id: PaneID(), directory: "/elsewhere", claudeSession: session)
        #expect(saved.directory == "/tmp/project")
        // Also when nothing was said yet: it may run in the background, which
        // the stand-in finds out.
        #expect(saved.resumeCommand == "claude --resume \(id)")
        #expect(SavedState.Pane(id: PaneID(), directory: "/elsewhere").resumeCommand == nil)
        try "".write(toFile: transcript, atomically: true, encoding: .utf8)
        #expect(saved.resumeCommand == "claude --resume \(id)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: integration.sessionsDirectory.path) == ["pane-1.json"])

        try run(end, pane: "pane-1", input: "{}")
        #expect(integration.claudeSession(inPane: "pane-1") == nil)
    }

    /// Runs a hook script as Claude does for a pane's session, or for the
    /// session in the background whose state is in `job`.
    private func hook(
        _ script: String, _ argument: String, _ integration: ShellIntegration, input: String, job: URL? = nil
    ) throws {
        let process = Process()
        process.executableURL = integration.shimDirectory.appendingPathComponent(script)
        process.arguments = [argument]
        process.environment = ["PATH": "/usr/bin:/bin", "TTYRANT_PANE_ID": "pane-1"]
            .merging(job.map { ["CLAUDE_JOB_DIR": $0.path] } ?? [:]) { $1 }
        let pipe = Pipe()
        process.standardInput = pipe
        try process.run()
        pipe.fileHandleForWriting.write(Data(input.utf8))
        try pipe.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    /// The folder of a job in the background, with Claude's state in it.
    private func job(_ name: String, in scratch: URL, movedFrom: String? = nil) throws -> URL {
        let folder = scratch.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(["movedFromSessionId": movedFrom]).write(to: folder.appendingPathComponent("state.json"))
        return folder
    }

    /// Everything Claude runs in the background with a pane's settings reports
    /// for that pane: the session that was moved, a copy, and an empty one that
    /// waits. Only the one the pane shows may take it or give it up.
    @Test(arguments: [true, false]) func aPaneFollowsItsSessionToTheBackgroundAndNoOther(isInState: Bool) throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let transcript = scratch.appendingPathComponent("first.jsonl")
        try #"{"type":"user"}"#.write(to: transcript, atomically: true, encoding: .utf8)
        func start(_ id: String, _ source: String, _ job: URL? = nil) throws {
            let input = #"{"hook_event_name":"SessionStart","source":"\#(source)","session_id":"\#(id)","transcript_path":"\#(transcript.path)"}"#
            try hook("ttyrant-session", "start", integration, input: input, job: job)
        }
        func end(_ id: String, _ reason: String, _ job: URL?) throws {
            let input = #"{"hook_event_name":"SessionEnd","reason":"\#(reason)","session_id":"\#(id)"}"#
            try hook("ttyrant-session", "end", integration, input: input, job: job)
        }
        var shown: String? { integration.claudeSession(inPane: "pane-1")?.id }
        let waiting = try job("waiting", in: scratch), copy = try job("copy", in: scratch)
        func others() throws {
            try start("waiting", "startup", waiting)
            try start("copy", "fork", copy)
        }

        // They do not take a pane without a session either.
        try others()
        #expect(shown == nil)
        try start("first", "startup")
        try others()
        #expect(shown == "first")
        if !isInState {
            try (#"{"type":"user"}"# + "\n" + #"{"type":"continued-in","continuedInSessionId":"moved-and-more"}"#)
                .write(to: transcript, atomically: true, encoding: .utf8)
        }
        let moved = try job("moved", in: scratch, movedFrom: isInState ? "first" : nil)
        try start("moved-and-more", "fork", moved)
        #expect(shown == "moved-and-more")
        try others()
        try end("copy", "prompt_input_exit", copy)
        #expect(shown == "moved-and-more")

        // A `/clear` in there, twice, and a restart by Claude.
        for (id, ended, source) in [("second", "clear", "clear"), ("third", "clear", "clear"), ("third", "other", "resume")] {
            try end(shown ?? "", ended, moved)
            try others()
            try start(id, source, moved)
            #expect(shown == id)
        }
        // The user stopped it.
        try end("third", "prompt_input_exit", moved)
        #expect(shown == nil)
        // A Claude started in the pane has it, whatever was there.
        try start("later", "startup")
        #expect(shown == "later")
    }

    @Test func theAppHearsOnlyOfTheSessionThatThePaneShows() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-jobs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The socket's path has to be short.
        let short = FileManager.default.temporaryDirectory.appendingPathComponent("tt-\(UUID().uuidString.prefix(8))")
        let app = ShellIntegration(root: short)
        try app.install()
        defer { try? FileManager.default.removeItem(at: short) }
        let heard = Heard()
        let listener = try AgentListener(path: app.agentSocket.path) { event, _ in heard.add(event.sessionID) }
        defer { listener.stop() }
        let moved = try job("moved", in: scratch, movedFrom: "first"), copy = try job("copy", in: scratch)
        func input(_ id: String, _ event: String, _ source: String = "") -> String {
            #"{"hook_event_name":"\#(event)","source":"\#(source)","session_id":"\#(id)"}"#
        }
        func say(_ id: String, _ event: String = "UserPromptSubmit", _ source: String = "", _ job: URL? = nil) throws {
            try hook("ttyrant-hook", "", app, input: input(id, event, source), job: job)
        }
        try hook("ttyrant-session", "start", app, input: input("first", "SessionStart", "startup"))
        try say("first")
        try say("copy", "SessionStart", "fork", copy)
        // This hook and the one that keeps the file run at once: either can be first.
        try say("moved", "SessionStart", "fork", moved)
        try hook("ttyrant-session", "start", app, input: input("moved", "SessionStart", "fork"), job: moved)
        try say("copy", "UserPromptSubmit", "", copy)
        try say("moved", "UserPromptSubmit", "", moved)
        try say("cleared", "SessionStart", "clear", moved)
        try say("cleared", "UserPromptSubmit", "", moved)
        try hook("ttyrant-session", "end", app, input: #"{"hook_event_name":"SessionEnd","reason":"prompt_input_exit"}"#, job: moved)
        try say("copy", "UserPromptSubmit", "", copy)
        try say("cleared", "SessionEnd", "", moved)
        let expected = ["first", "moved", "moved", "cleared", "cleared", "cleared"]
        for _ in 0..<100 where heard.all.count < expected.count { try await Task.sleep(for: .milliseconds(20)) }
        #expect(heard.all == expected)
    }

    /// It was moved in one pane, or has the id of a wrong one from before the
    /// stand-in gave it along, and is attached in another.
    @Test func aSessionReportsForThePaneItIsAttachedIn() async throws {
        let short = FileManager.default.temporaryDirectory.appendingPathComponent("tt-\(UUID().uuidString.prefix(8))")
        let app = ShellIntegration(root: short)
        try app.install()
        defer { try? FileManager.default.removeItem(at: short) }
        let heard = Heard()
        let listener = try AgentListener(path: app.agentSocket.path) { event, _ in heard.add(event.paneID) }
        defer { listener.stop() }
        let moved = try job("moved", in: short)
        try FileManager.default.createDirectory(at: app.sessionsDirectory, withIntermediateDirectories: true)
        // Attached in one pane, closed since, and then in another.
        for (pane, age) in [("pane-3", 60.0), ("pane-2", 0)] {
            let file = app.sessionsDirectory.appendingPathComponent("\(pane).json")
            try #"{"session_id":"s","job":"moved"}"#.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date() - age], ofItemAtPath: file.path)
        }
        try hook("ttyrant-session", "start", app, input: #"{"hook_event_name":"SessionStart","source":"startup","session_id":"own"}"#)
        let clear = #"{"hook_event_name":"SessionStart","source":"clear","session_id":"cleared"}"#
        try hook("ttyrant-hook", "", app, input: clear, job: moved)
        try hook("ttyrant-session", "start", app, input: clear, job: moved)
        for _ in 0..<100 where heard.all.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(heard.all == ["pane-2"])
        #expect(app.claudeSession(inPane: "pane-2")?.id == "cleared")
        #expect(app.claudeSession(inPane: "pane-1")?.id == "own")

        // The pane it was attached in last closes, and the other still has it.
        app.forgetClaudeSession(inPane: "pane-2")
        try hook("ttyrant-session", "start", app, input: clear, job: moved)
        #expect(app.claudeSession(inPane: "pane-2") == nil)
        #expect(app.claudeSession(inPane: "pane-3")?.id == "cleared")
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var sessions: [String?] = []
        var all: [String?] { lock.withLock { sessions } }
        func add(_ session: String?) { lock.withLock { sessions.append(session) } }
    }

    /// Panes were all terminals once and their saved form said nothing of
    /// a kind. It still says nothing for a terminal, so a file goes back and
    /// forth between an old build and a new one.
    @Test func aSavedTerminalNamesNoKindAndAnotherPaneNamesIts() throws {
        let terminal = SavedState.Pane(id: PaneID(), directory: "/somewhere")
        let written = String(decoding: try JSONEncoder().encode(terminal), as: UTF8.self)
        #expect(!written.contains("kind"))
        #expect(try JSONDecoder().decode(SavedState.Pane.self, from: Data(written.utf8)) == terminal)

        let query = SavedState.Pane(id: PaneID(), directory: nil, kind: "query", settings: ["driver": "postgres"])
        let read = try JSONDecoder().decode(SavedState.Pane.self, from: try JSONEncoder().encode(query))
        #expect(read.kind == "query")
        #expect(read.settings == ["driver": "postgres"])
        #expect(read == query)
    }

    /// Its session is kept apart from where the shell went, and a build that
    /// does not know the one reads the other.
    @Test func aPaneKeepsTheFolderOfItsShellAndThatOfItsSession() throws {
        let session = ClaudeSession(id: Self.session, directory: "/project", transcript: nil)
        var pane = SavedState.Pane(id: PaneID(), directory: nil, claudeSession: session)
        let before = pane
        #expect(pane.resumeEnvironment == ["TTYRANT_SAVED_SESSION": Self.session])
        pane.shellMoved(to: "/project")
        #expect(pane == before)
        for folder in ["/one", "/other"] { pane.shellMoved(to: folder) }
        pane = try JSONDecoder().decode(SavedState.Pane.self, from: JSONEncoder().encode(pane))
        #expect(pane.directory == "/other")
        #expect(pane.claudeSession == Self.session)
        #expect(pane.resumeEnvironment == ["TTYRANT_SAVED_SESSION": Self.session, "TTYRANT_SAVED_DIRECTORY": "/project"])
        pane.shellMoved(to: "/project")
        #expect(pane == before)
    }

    @Test func aSessionIdThatIsNotAUUIDIsNeverTyped() throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try "".write(toFile: transcript, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: transcript) }
        let payload = #"{"session_id":"x; rm -rf ~","transcript_path":"\#(transcript)"}"#
        let session = try #require(ClaudeSession(hookPayload: Data(payload.utf8)))
        #expect(SavedState.Pane(id: PaneID(), directory: nil, claudeSession: session).resumeCommand == "claude")
        #expect(ClaudeSession(hookPayload: Data("nonsense".utf8)) == nil)
    }

    // MARK: The claude stand-in

    /// Runs the stand-in in front of a fake `claude` that prints its
    /// arguments one to a line, after `pane=<id>` when it sees a pane id,
    /// and returns those lines.
    private func claude(
        _ arguments: [String], ours: String = #"{"hooks":{"Stop":[{"id":"ours"}]},"model":"ours"}"#,
        version: String = "2.1.335 (Claude Code)",
        behindAnotherStandIn: Bool = false, inHomeOnly: Bool = false, environment: [String: String] = [:]
    ) throws -> [String] {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        try ours.write(to: integration.claudeSettings, atomically: true, encoding: .utf8)
        let home = scratch.appendingPathComponent("home")
        let real = inHomeOnly
            ? home.appendingPathComponent(".local/bin") : scratch.appendingPathComponent("real bin")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let fake = real.appendingPathComponent("claude")
        try "#!/bin/sh\n[ \"$*\" != --version ] || { echo '\(version)'; exit; }\n[ -z \"$TTYRANT_PANE_ID\" ] || echo \"pane=$TTYRANT_PANE_ID\"\nprintf '%s\\n' \"$@\"\n"
            .write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try #"{"hooks":{"Stop":[{"id":"theirs"}]},"model":"theirs"}"#
            .write(to: scratch.appendingPathComponent("theirs.json"), atomically: true, encoding: .utf8)

        let shim = integration.shimDirectory.appendingPathComponent("claude")
        var path = [integration.shimDirectory.path] + (inHomeOnly ? [] : [real.path]) + ["/usr/bin", "/bin"]
        if behindAnotherStandIn {
            let other = scratch.appendingPathComponent("other bin")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: shim, to: other.appendingPathComponent("claude"))
            path.insert(other.path, at: 1)
        }

        let arguments = arguments.map { $0.replacingOccurrences(of: "@scratch", with: scratch.path) }
        let output = try run(
            shim.path, arguments,
            environment: environment.merging(["PATH": path.joined(separator: ":"), "HOME": home.path]) { $1 })
        return output.split(separator: "\n").map {
            $0.replacingOccurrences(of: integration.claudeSettings.path, with: "@ours")
                .replacingOccurrences(of: scratch.path, with: "@scratch")
        }
    }

    private static let session = "00000000-0000-4000-8000-0000000000aa"
    private static let running = #"[{"kind":"interactive","sessionId":"\#(session)"},"#
        + #"{"id":"0000beef","kind":"background","sessionId":"\#(session)","cwd":"/made/up"}]"#

    /// Runs the stand-in in a terminal, in front of a fake `claude` that
    /// answers `agents --json` with `agents`, a shell command. Returns what
    /// else that `claude` was started with, without our settings, and the
    /// session file of the pane as it was while an attached session ran.
    private func opened(
        _ arguments: [String], agents: String, attach: String = "exit 0", hasTranscript: Bool = true,
        transcripts: [String: String] = [:], environment: [String: String] = [:]
    ) throws -> (started: [String], session: ClaudeSession?, after: ClaudeSession?) {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let real = scratch.appendingPathComponent("real")
        let project = scratch.appendingPathComponent("home/.claude/projects/-made-up")
        for folder in [real, project] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for (id, lines) in transcripts {
            try lines.write(to: project.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8)
        }
        if hasTranscript, transcripts.isEmpty { try "".write(to: project.appendingPathComponent("\(Self.session).jsonl"), atomically: true, encoding: .utf8) }
        let file = integration.sessionsDirectory.appendingPathComponent("pane-1.json").path
        let fake = real.appendingPathComponent("claude")
        try """
            #!/bin/sh
            case $1 in
                --version) echo 2.1.335; exit ;;
                agents) \(agents); exit ;;
            esac
            [ "$1" != --settings ] || shift 2
            echo "$*" >>'\(scratch.path)/started'
            [ -z "$NOTES_FOLDER" ] || pwd >>'\(scratch.path)/started'
            if [ "$1" = attach ]; then
                seen() { cp '\(file)' '\(scratch.path)/seen'; }
                \(attach)
            fi

            """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let shim = integration.shimDirectory.appendingPathComponent("claude").path
        _ = try run(
            "/usr/bin/script", ["-q", "/dev/null", shim] + arguments,
            environment: environment.merging([
                "PATH": "\(integration.shimDirectory.path):\(real.path):/usr/bin:/bin", "TTYRANT_PANE_ID": "pane-1",
                "HOME": scratch.appendingPathComponent("home").path,
            ]) { $1 })
        let started = (try? String(contentsOf: scratch.appendingPathComponent("started"), encoding: .utf8)) ?? ""
        let seen = try? Data(contentsOf: scratch.appendingPathComponent("seen"))
        return (
            started.split(separator: "\n").map(String.init), seen.flatMap(ClaudeSession.init(hookPayload:)),
            integration.claudeSession(inPane: "pane-1"))
    }

    /// Claude refuses to resume a session that runs in the background when
    /// it is given settings.
    @Test(arguments: [[], ["--permission-mode", "default"]])
    func shimAttachesToASessionThatRunsInTheBackground(options: [String]) throws {
        let found = try opened(
            options + ["--resume", Self.session], agents: "echo '\(Self.running)'", attach: "sleep 3; seen; exit 0")
        #expect(found.started == ["attach 0000beef"])
        // It runs no SessionStart hook, so the stand-in says what it is.
        #expect(found.session?.id == Self.session)
        #expect(found.session?.directory == "/made/up")
        #expect(found.session?.transcript?.hasSuffix("/projects/-made-up/\(Self.session).jsonl") == true)
        #expect(found.after == nil)
    }

    /// It ended, Claude is too old to say, or it ended between the look and
    /// the attach.
    @Test(arguments: [
        ("echo '[]'", ["--resume \(session)"]),
        ("echo '[{\"kind\":\"interactive\",\"sessionId\":\"\(session)\"}]'", ["--resume \(session)"]),
        ("echo '[{\"kind\":\"background\",\"sessionId\":\"\(session)\"}]'", ["--resume \(session)"]),
        ("echo 'unknown option' >&2; exit 1", ["--resume \(session)"]),
        ("echo '\(running)'", ["attach 0000beef", "--resume \(session)"]),
    ])
    func shimResumesASessionThatDoesNotRunInTheBackground(agents: String, started: [String]) throws {
        let found = try opened(["--resume", Self.session], agents: agents, attach: "exit 1")
        #expect(found.started == started)
        #expect(found.after == nil)
    }

    /// Its end then is no reason to open the session again.
    @Test func shimDoesNotResumeASessionThatWasOpenForAWhile() throws {
        let found = try opened(["--resume", Self.session], agents: "echo '\(Self.running)'", attach: "sleep 4; seen; exit 1")
        #expect(found.started == ["attach 0000beef"])
        #expect(found.session?.id == Self.session)
        #expect(found.after == nil)
    }

    /// The pane's shell was in another folder than the session.
    @Test func shimResumesASavedSessionFromItsOwnFolder() throws {
        func started(_ known: String) throws -> [String] {
            try opened(
                ["--resume", Self.session], agents: "echo '[]'",
                environment: [known: Self.session, "TTYRANT_SAVED_DIRECTORY": "/usr/share", "NOTES_FOLDER": "1"]).started
        }
        #expect(try started("TTYRANT_SAVED_SESSION") == ["--resume \(Self.session)", "/usr/share"])
        #expect(try started("UNUSED").last != "/usr/share")
    }

    /// A project that was copied or moved has it twice.
    @Test(arguments: ["-a", "-b"]) func shimTakesTheConversationWrittenLast(newest: String) throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        for folder in ["-a", "-b"] {
            let project = scratch.appendingPathComponent("projects/\(folder)")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let file = project.appendingPathComponent("s.jsonl").path
            FileManager.default.createFile(atPath: file, contents: nil)
            try FileManager.default.setAttributes(
                [.modificationDate: Date() - (folder == newest ? 0 : 60)], ofItemAtPath: file)
        }
        let shim = try String(contentsOf: integration.shimDirectory.appendingPathComponent("claude"), encoding: .utf8)
        let start = try #require(shim.range(of: "transcript_of() {"))
        let end = try #require(shim.range(of: "\n}\n", range: start.upperBound..<shim.endIndex))
        let found = try run(
            "/bin/sh", ["-c", shim[start.lowerBound..<end.upperBound] + "transcript_of s"],
            environment: ["CLAUDE_CONFIG_DIR": scratch.path])
        #expect(found == "\(scratch.path)/projects/\(newest)/s.jsonl")
    }

    @Test func shimDoesNotWaitForAClaudeThatHangs() throws {
        let start = Date()
        let empty = ["TTYRANT_SAVED_SESSION": Self.session]
        // It may run in the background after all, so it is not given up.
        let found = try opened(
            ["--resume", Self.session], agents: "exec sleep 60", hasTranscript: false, environment: empty)
        #expect(found.started == ["--resume \(Self.session)"])
        #expect(Date().timeIntervalSince(start) < 40)
    }

    /// Nothing was said in the session of a restored pane.
    @Test func shimStartsAfreshForAnEmptySessionUnlessItRunsInTheBackground() throws {
        let empty = ["TTYRANT_SAVED_SESSION": Self.session]
        func started(_ agents: String, hasTranscript: Bool = false) throws -> [String] {
            try opened(
                ["--model", "opus", "--resume", Self.session], agents: agents, hasTranscript: hasTranscript,
                environment: empty
            ).started
        }
        #expect(try started("echo '[]'") == ["--model opus"])
        #expect(try started("echo '\(Self.running)'") == ["attach 0000beef"])
        #expect(try started("echo '[]'", hasTranscript: true) == ["--model opus --resume \(Self.session)"])
    }

    private static let moves: [([String: String], [String], Bool, String)] = [
        // Moved, with nothing said since, so without a conversation of its own.
        (["1": "said moved:2"], ["2"], true, "attach 2"),
        // Moved twice.
        (["1": "said moved:2", "2": "said moved:3"], ["3"], true, "attach 3"),
        (["1": "said moved:2", "2": "said moved:3", "3": "said"], [], true, "--resume 3"),
        // Ended with something said since, and with nothing.
        (["1": "said moved:2", "2": "said"], [], true, "--resume 2"),
        (["1": "said moved:2"], [], true, "--resume 1"),
        // Gone on with after one move, and then moved again.
        (["1": "moved:2 said moved:3"], ["2", "3"], true, "attach 3"),
        // The old one was gone on with after the move.
        (["1": "said moved:2 said"], ["2"], true, "--resume 1"),
        // It moved back: this ends.
        (["1": "moved:2", "2": "moved:1"], [], true, "--resume 1"),
        // Asked for by hand, not by the app.
        (["1": "said moved:2"], ["2"], false, "--resume 1"),
    ]

    /// The app knew only the session from before a move to the background: its
    /// hooks went elsewhere, or did not run. `2` stands for the one it went on
    /// in, and `3` for the one after that.
    @Test(arguments: moves)
    func shimFollowsASavedSessionToTheBackground(
        transcripts: [String: String], running: [String], isSaved: Bool, started: String
    ) throws {
        func id(_ name: some StringProtocol) -> String { "00000000-0000-4000-8000-00000000000\(name)" }
        let files = transcripts.map { name, lines in
            (id(name), lines.split(separator: " ").map { line in
                line == "said" ? #"{"type":"user"}"# + "\n" + #"{"type":"cost-state"}"#
                    : #"{"type":"continued-in","continuedInSessionId":"\#(id(line.dropFirst(6)))"}"#
            }.joined(separator: "\n") + "\n")
        }
        let listed = running.map { #"{"id":"\#($0)","kind":"background","sessionId":"\#(id($0))"}"# }.joined(separator: ",")
        let found = try opened(
            ["--resume", id("1")], agents: "echo '[\(listed)]'",
            transcripts: Dictionary(uniqueKeysWithValues: files),
            environment: isSaved ? ["TTYRANT_SAVED_SESSION": id("1")] : [:])
        let resumed = started.hasPrefix("--resume ") ? "--resume " + id(started.suffix(1)) : started
        #expect(found.started == [resumed])
    }

    /// `/clear` was used in the session after it moved: its job has the id from
    /// the move, and another session. What the app knew can be either of the
    /// first two. A conversation picked in a search is resumed as it is.
    @Test(arguments: ["old", "moved", "past", "by hand"]) func shimFindsASessionThatWasClearedInTheBackground(known: String) throws {
        let moved = "0000beef-0000-4000-8000-0000000000bb", now = "00000000-0000-4000-8000-0000000000cc"
        let asked = known == "old" ? Self.session : moved
        let variable = ["past": "TTYRANT_PAST_SESSION", "by hand": "UNUSED"][known] ?? "TTYRANT_SAVED_SESSION"
        let found = try opened(
            ["--resume", asked],
            agents: #"echo '[{"id":"0000beef","kind":"background","sessionId":"\#(now)","cwd":"/made/up"}]'"#,
            attach: "sleep 3; seen; exit 0",
            transcripts: [
                Self.session: #"{"type":"continued-in","continuedInSessionId":"\#(moved)"}"# + "\n",
                moved: #"{"type":"user"}"# + "\n",
            ], environment: [variable: asked])
        let isFollowed = variable == "TTYRANT_SAVED_SESSION"
        #expect(found.started == [isFollowed ? "attach 0000beef" : "--resume \(moved)"])
        // The app hears of the session it is now.
        #expect(found.session?.id == (isFollowed ? now : nil))
    }

    /// The moved session ended between the look and the attach.
    @Test func shimResumesTheOldSessionWhenTheMovedOneIsGone() throws {
        let next = "00000000-0000-4000-8000-0000000000bb"
        let found = try opened(
            ["--resume", Self.session],
            agents: #"echo '[{"id":"0000beef","kind":"background","sessionId":"\#(next)"}]'"#, attach: "exit 1",
            transcripts: [Self.session: #"{"type":"continued-in","continuedInSessionId":"\#(next)"}"# + "\n"],
            environment: ["TTYRANT_SAVED_SESSION": Self.session])
        #expect(found.started == ["attach 0000beef", "--resume \(Self.session)"])
    }

    @Test(arguments: [["-p", "--resume", session], ["--fork-session", "--resume", session], ["--resume", session, "hi"], ["--resume", "name"]])
    func shimLeavesOtherWaysToResumeAlone(arguments: [String]) throws {
        let found = try opened(arguments, agents: "echo '\(Self.running)'")
        #expect(found.started == [arguments.joined(separator: " ")])
    }

    private let merged = #"{"hooks":{"Stop":[{"id":"ours"},{"id":"theirs"}]},"model":"theirs"}"#

    @Test func shimAddsOurSettings() throws {
        let arguments = try claude(["--resume", "abc"])
        #expect(arguments.count == 4)
        #expect(arguments.first == "--settings")
        #expect(arguments[1].hasSuffix("/bin/../claude-settings.json"))
        #expect(Array(arguments[2...]) == ["--resume", "abc"])
    }

    /// Claude before 2.1.335 opened a dialog at every start, about the
    /// Interrupt hook in our settings.
    @Test(arguments: [
        ("2.1.334 (Claude Code)", true), ("2.0.400 (Claude Code)", true), ("1.9.999", true),
        ("2.1.335 (Claude Code)", false), ("2.1.1000", false), ("2.2.0", false), ("3.0.0", false),
        ("", false), ("no version", false),
    ])
    func shimLeavesOutTheInterruptHookForAnOlderClaude(version: String, isLeftOut: Bool) throws {
        let arguments = try claude(["hi"], version: version)
        #expect(arguments.count == 3)
        #expect(arguments[1].hasSuffix(
            isLeftOut ? "/bin/../claude-settings-without-interrupt.json" : "/bin/../claude-settings.json"))
        #expect(arguments.last == "hi")
    }

    @Test func theSettingsForAnOlderClaudeLackOnlyTheNewerHooksAndTheOneThatWaits() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        func hooks(_ file: URL) throws -> [String: Any] {
            let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            return try #require(settings?["hooks"] as? [String: Any])
        }
        var all = try hooks(integration.claudeSettings)
        #expect(all.removeValue(forKey: "Interrupt") != nil)
        #expect(all.removeValue(forKey: "PostModelSwitch") != nil)
        var stop = try #require(all["Stop"] as? [[String: Any]])
        let waiting = try #require((stop.removeLast()["hooks"] as? [[String: Any]])?.first)
        #expect(waiting["asyncRewake"] as? Bool == true)
        #expect((waiting["command"] as? String)?.hasSuffix(" news") == true)
        #expect(stop.count == 1)
        all["Stop"] = stop
        #expect(try NSDictionary(dictionary: hooks(integration.claudeSettingsWithoutInterrupt)).isEqual(to: all))
    }

    @Test func shimPassesThePaneIdToTheAgentStartedInThePane() throws {
        let arguments = try claude(["hi"], environment: ["TTYRANT_PANE_ID": "pane-1"])
        #expect(arguments.first == "pane=pane-1")
        #expect(arguments[1] == "--settings")
    }

    /// A claude started by the pane's Claude session (its Bash tool, a
    /// script) reported as the pane's agent and deleted its restore record.
    @Test func aClaudeStartedByClaudeGetsNoPaneIdAndNoHooks() throws {
        let arguments = try claude(
            ["-p", "hi"], environment: ["TTYRANT_PANE_ID": "pane-1", "CLAUDECODE": "1"])
        #expect(arguments == ["-p", "hi"])
    }

    /// A dev build started from a pane of the installed app has both
    /// stand-ins on PATH; each took the other for the real one and they ran
    /// each other forever.
    @Test func shimSkipsAnotherStandIn() throws {
        let arguments = try claude(["hi"], behindAnotherStandIn: true)
        #expect(arguments.count == 3)
        #expect(arguments[1].hasSuffix("/bin/../claude-settings.json"))
        #expect(arguments.last == "hi")
    }

    /// The app started from the Dock has launchd's PATH, which leaves out
    /// ~/.local/bin, where Claude's installer puts it.
    @Test func shimFindsClaudeInItsInstallFolderWhenPathLacksIt() throws {
        let arguments = try claude(["hi"], inHomeOnly: true)
        #expect(arguments.count == 3)
        #expect(arguments.first == "--settings")
        #expect(arguments.last == "hi")
    }

    @Test func shimSaysHowToInstallClaudeCodeWhenThereIsNone() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Without Homebrew's folders, where this Mac may have a real claude.
        let shim = integration.shimDirectory.appendingPathComponent("claude")
        let script = try String(contentsOf: shim, encoding: .utf8)
        let homebrew = ":/opt/homebrew/bin:/usr/local/bin"
        try #require(script.contains(homebrew))
        try script.replacingOccurrences(of: homebrew, with: "").write(to: shim, atomically: false, encoding: .utf8)

        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [shim.path]
        process.environment = ["PATH": "\(integration.shimDirectory.path):/usr/bin:/bin", "HOME": scratch.path]
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 127)
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        #expect(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            == "ttyrant: Claude Code is not installed. To install it: brew install --cask claude-code\n")
    }

    @Test func shimMergesASettingsFileIntoOurs() throws {
        #expect(try claude(["-p", "--settings", "@scratch/theirs.json", "hi"]) == ["--settings", merged, "-p", "hi"])
    }

    @Test func shimMergesInlineSettingsIntoOurs() throws {
        let theirs = #" {"hooks":{"Stop":[{"id":"theirs"}]},"model":"theirs"}"#
        #expect(try claude(["--settings=\(theirs)", "hi"]) == ["--settings", merged, "hi"])
    }

    /// A session moved to the background has another pane's environment, but
    /// keeps the settings.
    @Test func shimPutsThePaneIdInTheSettings() throws {
        func pane(_ arguments: [String]) throws -> [String] {
            let given = try claude(arguments, environment: ["TTYRANT_PANE_ID": "pane-1"])
            #expect(given[1] == "--settings" && given.last == "hi")
            let settings = try #require(JSONSerialization.jsonObject(with: Data(given[2].utf8)) as? [String: Any])
            #expect((settings["hooks"] as? [String: Any])?["Stop"] != nil)
            return try #require(settings["env"] as? [String: String]).map { "\($0)=\($1)" }.sorted()
        }
        #expect(try pane(["hi"]) == ["TTYRANT_PANE_ID=pane-1"])
        #expect(try pane(["--settings", #"{"env":{"A":"b"}}"#, "hi"]) == ["A=b", "TTYRANT_PANE_ID=pane-1"])
        #expect(try pane(["--settings", "@scratch/theirs.json", "hi"]) == ["TTYRANT_PANE_ID=pane-1"])
    }

    @Test func shimPassesSettingsItCannotReadAlone() throws {
        #expect(try claude(["--settings", "@scratch/missing.json"]) == ["--settings", "@scratch/missing.json"])
        #expect(try claude(["--settings", "{broken"]) == ["--settings", "{broken"])
    }

    @Test func shimLeavesArgumentsAfterADoubleDashAlone() throws {
        let arguments = try claude(["--", "--settings", "x y"])
        #expect(Array(arguments[2...]) == ["--", "--settings", "x y"])
    }

    // MARK: zsh

    @Test func zshRunsTheUsersStartupFilesThenReportsToTheTerminal() throws {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let home = scratch.appendingPathComponent("home dir é")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try "export FROM_ZSHENV=1\n".write(to: home.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        // A startup file that pushes the shims off the front of PATH, as path_helper does.
        try "export FROM_ZSHRC=1\nPATH=/usr/bin:$PATH\n"
            .write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        var environment = integration.environment(
            ["PATH": "/usr/bin:/bin", "HOME": home.path], shell: "/bin/zsh", paneID: "p")
        environment["HOST"] = "testhost"
        let script = """
            cd "$HOME"; _ttyrant_preexec; (exit 3); _ttyrant_precmd; _ttyrant_precmd
            print -r -- "|$FROM_ZSHENV|$FROM_ZSHRC|${ZDOTDIR-unset}|$path[1]|"
            """
        let output = try run("/bin/zsh", ["-i", "-c", script], environment: environment)

        // The file system decides how the accent is stored, so encode the path as it came back.
        let encodedHome = try #require(home.path.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn: "/._~-").union(.init(charactersIn: "a"..."z"))
                .union(.init(charactersIn: "A"..."Z")).union(.init(charactersIn: "0"..."9"))))
        #expect(encodedHome.contains("home%20dir%20e%CC%81") || encodedHome.contains("home%20dir%20%C3%A9"))
        let prompt = "\u{1b}]7;file://testhost\(encodedHome)\u{07}\u{1b}]133;A\u{07}"
        #expect(output.hasPrefix("\u{1b}]133;C\u{07}\u{1b}]133;D;3\u{07}\(prompt)\(prompt)|"), "output was: \(output.debugDescription)")
        #expect(output.hasSuffix("|1|1|unset|\(integration.shimDirectory.path)|\n"), "output was: \(output.debugDescription)")
    }

    // MARK: bash

    /// A bash 4 or later to test the POSIX-mode start with, if one is installed.
    private static let modernBash: String? = {
        let candidates = [ProcessInfo.processInfo.environment["TTYRANT_TEST_BASH"], "/opt/homebrew/bin/bash", "/usr/local/bin/bash"]
        return candidates.compactMap { $0 }.first { ShellIntegration.bashReadsENV($0) }
    }()

    @Test func theBashMacOSShipsRunsTheProfileThenReportsToTheTerminal() throws {
        try checkBash("/bin/bash")
    }

    // CI names its bash, so there a missing one fails rather than skips.
    @Test(.enabled(if: modernBash != nil || ProcessInfo.processInfo.environment["TTYRANT_TEST_BASH"] != nil,
                   "no bash 4 or later installed"))
    func aNewerBashStartsAsALoginShellRunsTheProfileThenReportsToTheTerminal() throws {
        let bash = try #require(Self.modernBash)
        #expect(ShellIntegration(root: URL(fileURLWithPath: "/x")).arguments(shell: bash) == ["-l"])
        let output = try checkBash(bash, extra: "shopt -q login_shell && echo -n login; echo -n \"[${HISTFILE#$HOME}]\"; ")
        // A real login shell, keeping bash's own history file, not POSIX mode's.
        #expect(output.contains("login[/.bash_history]|"), "output was: \(output.debugDescription)")
    }

    @discardableResult
    private func checkBash(_ bash: String, extra: String = "") throws -> String {
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let home = scratch.appendingPathComponent("home dir é")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // A profile that pushes the shims off the front of PATH, as path_helper
        // does, and has a prompt command of its own; and a .bashrc a login shell
        // must not run.
        try "export FROM_PROFILE=1\nPATH=/usr/bin:$PATH\nPROMPT_COMMAND='echo -n theirs;'\n"
            .write(to: home.appendingPathComponent(".bash_profile"), atomically: true, encoding: .utf8)
        try "export FROM_BASHRC=1\n".write(to: home.appendingPathComponent(".bashrc"), atomically: true, encoding: .utf8)

        var environment = integration.environment(
            ["PATH": "/usr/bin:/bin", "HOME": home.path], shell: bash, paneID: "p")
        environment["HOSTNAME"] = "testhost"
        let script = """
            cd "$HOME"; _ttyrant_arm; _ttyrant_preexec; (exit 3); _ttyrant_precmd; _ttyrant_precmd
            \(extra)echo "|$FROM_PROFILE|${FROM_BASHRC-no}|${ENV-unset}|${TTYRANT_BASH_LOGIN-unset}|${PATH%%:*}|$PROMPT_COMMAND|"
            """
        let output = try run(bash, integration.arguments(shell: bash) + ["-i", "-c", script], environment: environment)

        let encodedHome = try #require(home.path.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn: "/._~-").union(.init(charactersIn: "a"..."z"))
                .union(.init(charactersIn: "A"..."Z")).union(.init(charactersIn: "0"..."9"))))
        let prompt = "\u{1b}]7;file://testhost\(encodedHome)\u{07}\u{1b}]133;A\u{07}"
        #expect(output.hasPrefix("\u{1b}]133;C\u{07}\u{1b}]133;D;3\u{07}\(prompt)\(prompt)"), "output was: \(output.debugDescription)")
        #expect(output.hasSuffix(
            "|1|no|unset|unset|\(integration.shimDirectory.path)|_ttyrant_precmd\necho -n theirs;\n_ttyrant_arm|\n"),
            "output was: \(output.debugDescription)")
        return output
    }

    // MARK: fish

    private static let fish: String? = [
        ProcessInfo.processInfo.environment["TTYRANT_TEST_FISH"], "/opt/homebrew/bin/fish", "/usr/local/bin/fish",
    ].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test(.enabled(if: fish != nil || ProcessInfo.processInfo.environment["TTYRANT_TEST_FISH"] != nil,
                   "fish is not installed"))
    func fishRunsTheUsersConfigThenReportsToTheTerminal() throws {
        let fish = try #require(Self.fish)
        let (integration, scratch) = try installed()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let home = scratch.appendingPathComponent("home dir é")
        let config = home.appendingPathComponent(".config/fish")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try "set -gx FROM_CONFIG 1\nset -gx PATH /usr/bin $PATH\n"
            .write(to: config.appendingPathComponent("config.fish"), atomically: true, encoding: .utf8)

        let environment = integration.environment(
            ["PATH": "/usr/bin:/bin", "HOME": home.path, "XDG_DATA_DIRS": "/their/share"], shell: fish, paneID: "p")
        let script = """
            cd $HOME; __ttyrant_prompt
            echo "|$FROM_CONFIG|$XDG_DATA_DIRS|$PATH[1]|"(functions -q __ttyrant_report; and echo ours; or echo own)
            functions -q __ttyrant_report; and begin; __ttyrant_preexec; false; __ttyrant_postexec; __ttyrant_report; end
            """
        let output = try run(fish, integration.arguments(shell: fish) + ["-i", "-c", script], environment: environment)
        #expect(output.contains("|1|/their/share|\(integration.shimDirectory.path)|"), "output was: \(output.debugDescription)")

        // fish 4 reports to the terminal itself; earlier ones get ours.
        let major = try run(fish, ["-c", "string split -f1 . -- $version"], environment: [:])
        if (Int(major.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) >= 4 {
            #expect(output.hasSuffix("|own\n"), "output was: \(output.debugDescription)")
        } else {
            let encodedHome = try #require(home.path.addingPercentEncoding(
                withAllowedCharacters: CharacterSet(charactersIn: "/._~-").union(.init(charactersIn: "a"..."z"))
                    .union(.init(charactersIn: "A"..."Z")).union(.init(charactersIn: "0"..."9"))))
            #expect(output.contains("|ours\n\u{1b}]133;C\u{07}\u{1b}]133;D;1\u{07}\u{1b}]7;file://"),
                    "output was: \(output.debugDescription)")
            #expect(output.hasSuffix("\(encodedHome)\u{07}\u{1b}]133;A\u{07}"), "output was: \(output.debugDescription)")
        }
    }
}
