import Foundation

/// What a subagent did, from its own transcript: what it was asked, the
/// tool calls it made and what it reported back, with the tokens it used.
public struct SubagentActivity: Equatable, Sendable {
    /// One tool call, as the transcript has it.
    public struct Call: Equatable, Identifiable, Sendable {
        /// Claude's id for the call.
        public let id: String
        public var name: String
        public var detail: String?
        /// The whole of what `detail` is a line of, such as a command with
        /// every line, to copy.
        public var input: String?
        /// When it was asked for. Nil when the record does not say.
        public var date: Date?
        public var failed = false

        public init(
            id: String, name: String, detail: String? = nil, input: String? = nil, date: Date? = nil, failed: Bool = false
        ) {
            self.id = id
            self.name = name
            self.detail = detail
            self.input = input
            self.date = date
            self.failed = failed
        }

        public var line: String { detail.map { "\(name): \($0)" } ?? name }
    }

    /// The prompt it was started with.
    public var prompt: String?
    /// Its tool calls, in the order it made them.
    public var calls: [Call] = []
    /// What it said last, as Markdown: its final report once it is done.
    /// Nil while its latest word is a tool call.
    public var report: String?
    public var tokens: TranscriptTokens?

    public init(prompt: String? = nil, calls: [Call] = [], report: String? = nil, tokens: TranscriptTokens? = nil) {
        self.prompt = prompt
        self.calls = calls
        self.report = report
        self.tokens = tokens
    }
}

/// Reads a subagent's transcript as it grows, a little more each time, into
/// a `SubagentActivity`. The format is Claude Code's own and may change: a
/// record that cannot be read is skipped.
public struct SubagentReader: Sendable {
    public let path: String
    private var lines: TranscriptLines
    private var tokens: TokenReader
    private var prompt: String?
    /// The first thing Claude Code told it by itself, such as a skill's text.
    private var told: String?
    private var calls: [SubagentActivity.Call] = []
    /// Where each call is in `calls`, by its id.
    private var places: [String: Int] = [:]
    private var report: String?

    private static let marks = ["\"assistant\"", "\"user\""].map { Data($0.utf8) }

    /// The tools a subagent hands its report back with. What they are given
    /// is the report, not work it did.
    private static let handback = "SubagentHandback"
    private static let structured = "StructuredOutput"

    public init(path: String) {
        self.path = path
        lines = TranscriptLines(path: path)
        tokens = TokenReader(path: path)
    }

    /// What has been read so far, or nil when the transcript gave nothing.
    public var activity: SubagentActivity? {
        let activity = SubagentActivity(prompt: prompt ?? told, calls: calls, report: report, tokens: tokens.tokens)
        return activity == SubagentActivity() ? nil : activity
    }

    /// Reads what the transcript has gained since the last read. A
    /// transcript that shrank was written over, so is read again.
    public mutating func read() {
        if lines.wasWrittenOver { self = SubagentReader(path: path) }
        while let next = lines.next() { next.forEach { note($0) } }
    }

    /// Reads part of a transcript, which goes on from the last part.
    mutating func read(_ data: Data) {
        lines.lines(adding: data).forEach { note($0) }
    }

    private mutating func note(_ line: Data) {
        tokens.note(line)
        // Most lines are neither side's words; skip them without parsing.
        guard Self.marks.contains(where: { line.range(of: $0) != nil }),
            let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let message = record["message"] as? [String: Any]
        else { return }
        switch record["type"] as? String {
        case "user": note(asked: message, record)
        case "assistant": note(said: message, record)
        default: break
        }
    }

    /// The subagent's side: what it said and the tools it called.
    private mutating func note(said message: [String: Any], _ record: [String: Any]) {
        for block in message["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                if let text = Self.text(block["text"]) { report = text }
            case "tool_use":
                guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                let input = block["input"] as? [String: Any] ?? [:]
                if name == Self.handback {
                    report = Self.text(input["message"]) ?? report
                } else if name == Self.structured {
                    report = Self.fenced(input) ?? report
                } else if places[id] == nil {
                    // What it said before a call led up to it: not a report.
                    report = nil
                    places[id] = calls.count
                    calls.append(
                        .init(
                            id: id, name: name, detail: AgentEvent.detail(input), input: AgentEvent.text(input),
                            date: Self.date(record["timestamp"])))
                }
            default:
                continue
            }
        }
    }

    /// The other side: the prompt first, then the results of its calls.
    private mutating func note(asked message: [String: Any], _ record: [String: Any]) {
        if let blocks = message["content"] as? [[String: Any]] {
            var texts: [String] = []
            for block in blocks {
                switch block["type"] as? String {
                case "tool_result":
                    if block["is_error"] as? Bool == true, let place = (block["tool_use_id"] as? String).flatMap({ places[$0] }) {
                        calls[place].failed = true
                    }
                case "text":
                    if let text = Self.text(block["text"]) { texts.append(text) }
                default:
                    continue
                }
            }
            if !texts.isEmpty { note(prompt: texts.joined(separator: "\n\n"), record) }
        } else if let text = Self.text(message["content"]) {
            note(prompt: text, record)
        }
    }

    /// The first thing it was told is its prompt. What Claude Code tells it
    /// by itself, before or after, is not, unless there is nothing else:
    /// one a skill starts is told the skill's text and no more.
    private mutating func note(prompt text: String, _ record: [String: Any]) {
        if record["isMeta"] as? Bool == true {
            told = told ?? text
        } else {
            prompt = prompt ?? text
        }
    }

    private static func text(_ value: Any?) -> String? {
        let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    /// A report made as data, to show as it is.
    private static func fenced(_ input: [String: Any]) -> String? {
        guard !input.isEmpty,
            let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return "```json\n\(String(decoding: data, as: UTF8.self))\n```"
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) }
    }
}
