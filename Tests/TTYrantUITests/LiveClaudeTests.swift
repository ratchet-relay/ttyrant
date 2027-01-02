import Foundation
import Network
import Testing
import TerminalEngine
@testable import TTYrantKit

/// Runs a real Claude Code behind our stand-in and checks that its hooks
/// still tell the app what the app needs. Only with `TTYRANT_TEST_CLAUDE`,
/// the path of a `claude`: the "Claude Code" workflow runs it every day on
/// the newest version and the oldest one we support.
///
/// Claude gets a home of its own, a made-up key, and a server here in place
/// of the API, so it needs no account and sends nothing to anybody.
@Suite struct LiveClaudeTests {
    private static let claude = ProcessInfo.processInfo.environment["TTYRANT_TEST_CLAUDE"]

    @Test(.enabled(if: claude != nil, "TTYRANT_TEST_CLAUDE names no claude"), .timeLimit(.minutes(2)))
    func claudeStartsWithoutAWarningAndItsHooksReport() async throws {
        let real = URL(fileURLWithPath: try #require(Self.claude))
        // Short: the socket's path has to fit in 104 bytes.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tt-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let home = scratch.appendingPathComponent("home")
        let work = scratch.appendingPathComponent("work")
        let config = home.appendingPathComponent("config")
        for folder in [work, config] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let integration = ShellIntegration(root: scratch.appendingPathComponent("share"))
        try integration.install()

        // Past the questions a first run asks.
        let key = "sk-ant-api03-not-a-real-key-00000000000000000000"
        let answered: [String: Any] = [
            "hasCompletedOnboarding": true, "theme": "dark",
            "customApiKeyResponses": ["approved": [String(key.suffix(20))], "rejected": []],
            // Claude knows a folder by its real path, and a temporary one is
            // behind a link that Foundation leaves in.
            "projects": [try #require(realpath(work.path, nil).map { String(cString: $0) }): ["hasTrustDialogAccepted": true, "hasCompletedProjectOnboarding": true]],
        ]
        try JSONSerialization.data(withJSONObject: answered).write(to: config.appendingPathComponent(".claude.json"))

        let server = try await FakeAPI.start()
        defer { server.stop() }
        let events = Events()
        let waits = Waits()
        let listener = try AgentListener(path: integration.agentSocket.path) { event, reply in
            events.add(event)
            // The app's answer to a permission request, as its Allow button gives it.
            if event.name == "PermissionRequest" { reply?.send(AgentReply.allow) }
            if event.name == AgentEvent.newsWait, let reply { waits.add(reply) }
        }
        defer { listener.stop() }

        let environment = integration.environment(
            [
                "PATH": "\(real.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": home.path, "SHELL": "/bin/zsh", "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
                "CLAUDE_CONFIG_DIR": config.path, "ANTHROPIC_API_KEY": key,
                "ANTHROPIC_BASE_URL": "http://127.0.0.1:\(server.port)",
                "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            ], shell: "/bin/zsh", paneID: "live")
        let screen = Screen()
        let terminal = try PTYProcess(
            .init(
                executable: integration.shimDirectory.appendingPathComponent("claude").path,
                arguments: ["--permission-mode", "default"], environment: environment, directory: work.path,
                columns: 120, rows: 40),
            callbackQueue: DispatchQueue(label: "live-claude"), onOutput: { screen.add($0) }, onExit: { _ in })
        defer { terminal.terminate() }

        /// Waits for a hook's report and gives it; fails with the screen's text.
        func report(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> AgentEvent {
            for _ in 0..<400 {
                if let event = events.take(name) { return event }
                try await Task.sleep(for: .milliseconds(50))
            }
            Issue.record(
                "No \(name) in 20 seconds. Reported: \(events.names). On screen: \(screen.lines.suffix(3000))",
                sourceLocation: sourceLocation)
            throw CancellationError()
        }
        /// Types a line. Claude takes a fast one for a paste, Return and all,
        /// so Return goes by itself.
        func type(_ text: String) async throws {
            terminal.write(Array(text.utf8)[...])
            try await Task.sleep(for: .milliseconds(700))
            terminal.write([13])
        }

        let start: AgentEvent
        do {
            start = try await report("SessionStart")
        } catch {
            #expect(!screen.squeezed.contains("SettingsWarning"), "Claude does not accept our settings")
            throw error
        }
        #expect(start.paneID == "live")
        #expect(start.reason == "startup")
        #expect(start.sessionID != nil)
        #expect(start.transcriptPath != nil)
        try await Task.sleep(for: .seconds(1))
        #expect(!screen.squeezed.contains("SettingsWarning"), "Claude does not accept our settings")
        #expect(integration.claudeSession(inPane: "live")?.id == start.sessionID)

        // A turn that asks to run a command, is allowed to, and finishes.
        try await type("run the tool")
        #expect(try await report("UserPromptSubmit").prompt == "run the tool")
        #expect(try await report("PreToolUse").toolName == "Bash")
        // All of it is there to show beside Allow, not just its first line.
        #expect(try await report("PermissionRequest").toolRequest == FakeAPI.command)
        #expect(try await report("PostToolUse").toolName == "Bash")
        #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("made").path))
        #expect(try await report("Stop").lastMessage == FakeAPI.answer)

        // A turn stopped with Esc, which 2.1.335 was the first to report. From
        // then on a hook also waits after each turn, for news to wake Claude with.
        let version = try #require(Self.version(of: real))
        if version.compare("2.1.335", options: .numeric) != .orderedAscending {
            _ = try await report(AgentEvent.newsWait)
            try await Task.sleep(for: .seconds(1))
            let news = PullRequestNews(number: 12, event: .merged)
            #expect(waits.answer(PullRequestNews.message([news])))
            let woken = try #require(try await report("UserPromptSubmit").prompt)
            #expect(PullRequestNews.lines(in: woken) == ["Pull request 12 was merged."])
            _ = try await report("Stop")
            _ = try await report(AgentEvent.newsWait)

            try await type(FakeAPI.hold)
            _ = try await report("UserPromptSubmit")
            try await Task.sleep(for: .seconds(1))
            terminal.write([27])
            _ = try await report("Interrupt")
        }

        // Control-U clears the prompt that Esc put back, and Control-C twice in
        // a row leaves. Never a third: Claude has given the terminal back by
        // then, so it is a signal that ends Claude before its hook reports.
        for key: UInt8 in [0x15, 3, 3] {
            terminal.write([key])
            try await Task.sleep(for: .milliseconds(150))
        }
        _ = try await report("SessionEnd")

        // One that prints its answer exits, and does not stay for news.
        let exit = Exit()
        let printing = try PTYProcess(
            .init(
                executable: integration.shimDirectory.appendingPathComponent("claude").path,
                arguments: ["-p", "hello"], environment: environment, directory: work.path, columns: 120, rows: 40),
            callbackQueue: DispatchQueue(label: "live-claude-print"), onOutput: { _ in }, onExit: { _ in exit.come() })
        defer { printing.terminate() }
        _ = try await report("Stop")
        for _ in 0..<200 where !exit.hasCome { try await Task.sleep(for: .milliseconds(50)) }
        #expect(exit.hasCome, "claude -p is still running 10 seconds after its turn")
    }

    private static func version(of claude: URL) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = claude
        process.arguments = ["--version"]
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: " ").first.map(String.init)
    }
}

/// The hooks that wait for news.
private final class Waits: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [AgentReply] = []

    func add(_ reply: AgentReply) { lock.withLock { replies.append(reply) } }
    /// Answers the latest. Whether it was still there to hear it.
    func answer(_ text: String) -> Bool { lock.withLock { replies.last?.send(text) ?? false } }
}

private final class Exit: @unchecked Sendable {
    private let lock = NSLock()
    private var came = false

    func come() { lock.withLock { came = true } }
    var hasCome: Bool { lock.withLock { came } }
}

/// The hooks' reports, in the order they came.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [AgentEvent] = []
    private var all: [String] = []

    func add(_ event: AgentEvent) {
        lock.withLock {
            waiting.append(event)
            all.append(event.name)
        }
    }

    /// The first report by this name not taken yet.
    func take(_ name: String) -> AgentEvent? {
        lock.withLock { waiting.firstIndex { $0.name == name }.map { waiting.remove(at: $0) } }
    }

    var names: [String] { lock.withLock { all } }
}

/// Everything Claude has drawn, without the escape sequences.
private final class Screen: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    func add(_ new: ArraySlice<UInt8>) { lock.withLock { bytes += new } }

    var text: String {
        String(decoding: lock.withLock { bytes }, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}\\[[0-9;?<>=]*[A-Za-z]", with: "", options: .regularExpression)
    }
    /// The text on one line, for a failure's message.
    var lines: String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .controlCharacters.union(.whitespaces)) }
            .filter { !$0.isEmpty }.joined(separator: " | ")
    }
    /// Without spaces: Claude moves the cursor over some instead of printing them.
    var squeezed: String { text.filter { !$0.isWhitespace } }
}

/// Stands in for the Messages API. It has Claude run one command, then says
/// it is done; a prompt with `hold` in it gets no answer.
private final class FakeAPI: @unchecked Sendable {
    static let answer = "All done."
    /// The command it has Claude run.
    static let command = "echo checking the build\ntouch made"
    /// Not words: Claude's own instructions come with every request.
    static let hold = "ttyrant-hold-this-one"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-api")
    private var connections: [NWConnection] = []
    let port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start() async throws -> FakeAPI {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let box = Box()
        listener.newConnectionHandler = { box.api?.accept($0) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "fake-api-listener"))
        }
        let api = FakeAPI(listener: listener, port: port)
        box.api = api
        return api
    }

    private final class Box: @unchecked Sendable { weak var api: FakeAPI? }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    private func accept(_ connection: NWConnection) {
        queue.async { self.connections.append(connection) }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ held: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, ended, error in
            guard let self else { return }
            let held = held + (data ?? Data())
            if let (head, body) = Self.request(in: held) {
                self.answer(connection, head: head, body: body)
            } else if !ended, error == nil {
                self.read(connection, held)
            }
        }
    }

    /// The request's head and body, once all of it is in.
    private static func request(in data: Data) -> (String, Data)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        let body = data[end.upperBound...]
        return body.count >= length ? (head, Data(body)) : nil
    }

    private func answer(_ connection: NWConnection, head: String, body: Data) {
        let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        guard head.hasPrefix("POST"), head.contains("/v1/messages"), !head.contains("count_tokens") else {
            return send(connection, status: "404 Not Found", type: "application/json", body: "{}")
        }
        let text = String(decoding: body, as: UTF8.self)
        if text.contains(Self.hold) { return }
        // Claude also asks for things of its own, such as a title: those come
        // without the Bash tool.
        let hasBash = (request["tools"] as? [[String: Any]])?.contains { $0["name"] as? String == "Bash" } ?? false
        let block: [String: Any] = hasBash && !text.contains("toolu_ttyrant")
            ? ["type": "tool_use", "id": "toolu_ttyrant", "name": "Bash", "input": ["command": Self.command, "description": "Make a file"]]
            : ["type": "text", "text": Self.answer]
        let stop = block["type"] as? String == "tool_use" ? "tool_use" : "end_turn"
        var message: [String: Any] = [
            "id": "msg_1", "type": "message", "role": "assistant", "model": request["model"] as? String ?? "claude",
            "content": [block], "stop_reason": stop, "stop_sequence": NSNull(),
            "usage": ["input_tokens": 1, "output_tokens": 1],
        ]
        guard request["stream"] as? Bool == true else {
            return send(connection, status: "200 OK", type: "application/json", body: Self.json(message))
        }
        message["content"] = [Any]()
        message["stop_reason"] = NSNull()
        var opening = block
        let delta: [String: Any]
        if stop == "tool_use" {
            opening["input"] = [String: Any]()
            delta = ["type": "input_json_delta", "partial_json": Self.json(block["input"] ?? [:])]
        } else {
            opening["text"] = ""
            delta = ["type": "text_delta", "text": Self.answer]
        }
        let events: [[String: Any]] = [
            ["type": "message_start", "message": message],
            ["type": "content_block_start", "index": 0, "content_block": opening],
            ["type": "content_block_delta", "index": 0, "delta": delta],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": stop, "stop_sequence": NSNull()], "usage": ["output_tokens": 1]],
            ["type": "message_stop"],
        ]
        send(
            connection, status: "200 OK", type: "text/event-stream",
            body: events.map { "event: \($0["type"] ?? "")\ndata: \(Self.json($0))\n\n" }.joined())
    }

    private func send(_ connection: NWConnection, status: String, type: String, body: String) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
