import Foundation

/// What fills a Claude session's context, by kind, over the whole session:
/// what Claude Code put in before the first prompt, and everything since.
public struct ContextBreakdown: Equatable, Sendable {
    public struct Part: Equatable, Sendable {
        /// What the tokens are, as people say it, such as `Skills`.
        public var kind: String
        public var tokens: Int

        public init(kind: String, tokens: Int) {
            self.kind = kind
            self.tokens = tokens
        }
    }

    /// The context's kinds, the largest first. They add up to `total`.
    public var parts: [Part]
    /// The tokens the session's first reply read: what the session started
    /// with, or a compaction started it over with.
    public var start: Int
    /// The tokens the latest reply read.
    public var total: Int
    /// Whether a compaction started it over, so `start` is what the
    /// session had after it.
    public var compacted: Bool

    /// What the session has added since it started.
    public var added: Int { max(0, total - start) }

    public init(parts: [Part], start: Int, total: Int, compacted: Bool = false) {
        self.parts = parts
        self.start = start
        self.total = total
        self.compacted = compacted
    }
}

/// Reads a transcript as it grows, a little more each time, into a
/// `ContextBreakdown`.
///
/// The transcript does not say how many tokens each thing in the context
/// took; each reply's usage says how many the context held when it was
/// asked. The tokens a reply added over the one before are shared among
/// what came between them, by size. The first reply's are shared the same
/// way at about four characters a token, and what is left is the system
/// prompt and tools, which the transcript does not hold.
public struct ContextReader: Sendable {
    public let path: String
    private var offset: UInt64 = 0
    /// The end of the last read, short of a line's end.
    private var partial = Data()

    /// The tokens of each kind so far.
    private var tokens: [String: Double] = [:]
    /// What came into the context since the latest reply, by kind, in
    /// characters.
    private var pending: [String: Int] = [:]
    private var start: Int?
    private var total = 0
    private var lastMessage: String?
    /// The system prompt and tools, as the session's first reply had them,
    /// once a compaction started the context over.
    private var compactedBase: Double?
    /// The tools Claude has called and not had the result of, by call id.
    private var tools: [String: String] = [:]

    /// What the system prompt and tool schemas count as.
    public static let base = "System prompt and tools"
    public static let prompts = "Your prompts"
    public static let replies = "Claude's replies"
    public static let summary = "Compaction summary"
    public static let kept = "Kept through compaction"
    public static let other = "Other"

    /// How much is read at once.
    static let chunk = 8 << 20
    /// About what an image costs, in characters.
    static let imageSize = 6000

    public init(path: String) {
        self.path = path
    }

    /// What has been read so far, or nil before the session's first reply.
    public var breakdown: ContextBreakdown? {
        guard let start else { return nil }
        let parts = tokens
            .map { ContextBreakdown.Part(kind: $0.key, tokens: Int($0.value.rounded())) }
            .filter { $0.tokens > 0 }
            .sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.kind < $1.kind }
        return ContextBreakdown(parts: parts, start: start, total: total, compacted: compactedBase != nil)
    }

    /// Reads what the transcript has gained since the last read. A
    /// transcript that shrank was written over, so is read again.
    public mutating func read() {
        guard let file = FileHandle(forReadingAtPath: path) else { return }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        if size < offset { self = ContextReader(path: path) }
        try? file.seek(toOffset: offset)
        while offset < size {
            guard let data = try? file.read(upToCount: Self.chunk), !data.isEmpty else { break }
            offset += UInt64(data.count)
            read(data)
        }
    }

    /// Reads part of a transcript, which goes on from the last part.
    public mutating func read(_ data: Data) {
        var bytes = partial
        bytes.append(data)
        guard let end = bytes.lastIndex(of: UInt8(ascii: "\n")) else {
            partial = bytes
            return
        }
        partial = Data(bytes[bytes.index(after: end)...])
        for line in bytes[..<end].split(separator: UInt8(ascii: "\n")) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                record["isSidechain"] as? Bool != true
            else { continue }
            note(record)
        }
    }

    private mutating func note(_ record: [String: Any]) {
        switch record["type"] as? String {
        case "attachment":
            // Only what was rendered went into the context.
            guard let attachment = record["attachment"] as? [String: Any],
                let type = attachment["type"] as? String,
                let rendered = record["rendered"]
            else { return }
            add(Self.attachmentKind(type), Self.size(rendered))
        case "user":
            guard let message = record["message"] as? [String: Any] else { return }
            let isSummary = record["isCompactSummary"] as? Bool == true
            if let text = message["content"] as? String {
                add(isSummary ? Self.summary : Self.prompts, text.utf8.count)
            } else if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    switch block["type"] as? String {
                    case "tool_result":
                        let tool = (block["tool_use_id"] as? String).flatMap { tools.removeValue(forKey: $0) }
                        add(tool.map { "\($0) results" } ?? "Tool results", Self.size(block["content"]))
                    case "image":
                        add(Self.prompts, Self.imageSize)
                    default:
                        add(isSummary ? Self.summary : Self.prompts, Self.size(block["text"]))
                    }
                }
            }
        case "assistant":
            guard let message = record["message"] as? [String: Any] else { return }
            // A reply comes as a record for each block, each with its usage.
            let id = message["id"] as? String
            if id == nil || id != lastMessage, let usage = message["usage"] as? [String: Any] {
                lastMessage = id
                let read = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                    .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
                if read > 0 { settle(read) }
            }
            for block in message["content"] as? [[String: Any]] ?? [] {
                if block["type"] as? String == "tool_use", let id = block["id"] as? String,
                    let name = block["name"] as? String
                {
                    tools[id] = name
                }
                add(Self.replies, Self.size(block["text"]) + Self.size(block["thinking"]) + Self.size(block["input"]))
            }
        case "system" where record["subtype"] as? String == "compact_boundary":
            // The context starts over from the summary, and the latest turns
            // it keeps, which the transcript does not write again.
            compactedBase = compactedBase ?? tokens[Self.base]
            tokens = [:]
            pending = [:]
            start = nil
            total = 0
        default:
            return
        }
    }

    private mutating func add(_ kind: String, _ size: Int) {
        guard size > 0 else { return }
        pending[kind, default: 0] += size
    }

    /// A reply read `read` tokens: shares out what came before it.
    private mutating func settle(_ read: Int) {
        defer {
            pending = [:]
            total = read
        }
        guard start != nil else {
            start = read
            let estimate = Double(pending.values.reduce(0, +)) / 4
            let scale = estimate > Double(read) ? Double(read) / estimate : 1
            for (kind, size) in pending { tokens[kind, default: 0] += Double(size) / 4 * scale }
            let rest = Double(read) - estimate * scale
            // The system prompt and tools are what they were before; the
            // rest is what the compaction kept.
            let base = min(rest, compactedBase ?? rest)
            tokens[Self.base] = base
            if rest > base { tokens[Self.kept] = rest - base }
            return
        }
        let added = read - total
        guard added > 0 else {
            // Claude Code cleared some of the context: shrink every kind.
            if added < 0, total > 0 {
                let scale = Double(read) / Double(total)
                for kind in tokens.keys { tokens[kind]! *= scale }
            }
            return
        }
        let size = pending.values.reduce(0, +)
        guard size > 0 else {
            tokens[Self.other, default: 0] += Double(added)
            return
        }
        for (kind, part) in pending { tokens[kind, default: 0] += Double(added) * Double(part) / Double(size) }
    }

    /// The characters of text in a value: its strings, and those of its
    /// arrays and objects.
    static func size(_ value: Any?) -> Int {
        switch value {
        case let text as String: text.utf8.count
        case let array as [Any]: array.reduce(0) { $0 + size($1) }
        case let object as [String: Any]: object.values.reduce(0) { $0 + size($1) }
        default: 0
        }
    }

    /// What people call an attachment Claude Code put in the context.
    static func attachmentKind(_ type: String) -> String {
        switch type {
        case "skill_listing": "Skills"
        case "instructions": "CLAUDE.md files"
        case "mcp_instructions_delta": "MCP server instructions"
        case "deferred_tools_delta": "Deferred tools"
        case "agent_listing_delta": "Agent types"
        case "environment": "Environment"
        case "session_context": "Session context"
        default:
            type.replacingOccurrences(of: "_", with: " ").prefix(1).uppercased()
                + type.replacingOccurrences(of: "_", with: " ").dropFirst()
        }
    }
}
