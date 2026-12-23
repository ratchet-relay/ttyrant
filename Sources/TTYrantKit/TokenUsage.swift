import Foundation

/// The tokens of one reply, or of several added up.
public struct TokenUsage: Codable, Equatable, Sendable {
    /// Read as new: neither from the cache nor written to it.
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    /// For one reply, the context it read.
    public var context: Int { input + cacheRead + cacheWrite }

    public static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(
            input: a.input + b.input, output: a.output + b.output,
            cacheRead: a.cacheRead + b.cacheRead, cacheWrite: a.cacheWrite + b.cacheWrite)
    }

    public static func - (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(
            input: a.input - b.input, output: a.output - b.output,
            cacheRead: a.cacheRead - b.cacheRead, cacheWrite: a.cacheWrite - b.cacheWrite)
    }

    /// The usage in a transcript's record, or nil when it is not all there.
    init?(record: [String: Any]) {
        func count(_ key: String) -> Int? {
            (record[key] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        }
        guard let input = count("input_tokens"), let output = count("output_tokens"),
            let cacheRead = count("cache_read_input_tokens"),
            let cacheWrite = count("cache_creation_input_tokens")
        else { return nil }
        self.init(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }

    /// The larger of each count.
    func largest(_ other: TokenUsage) -> TokenUsage {
        TokenUsage(
            input: max(input, other.input), output: max(output, other.output),
            cacheRead: max(cacheRead, other.cacheRead), cacheWrite: max(cacheWrite, other.cacheWrite))
    }
}

/// What a session or a subagent has used, from its transcript.
public struct TranscriptTokens: Equatable, Sendable {
    public struct Reply: Equatable, Sendable {
        /// The message's id.
        public var id: String
        /// The id of the model that wrote it, such as `claude-opus-5-5`.
        public var model: String?
        public var usage: TokenUsage

        public init(id: String, model: String?, usage: TokenUsage) {
            self.id = id
            self.model = model
            self.usage = usage
        }
    }

    /// Every reply once, in the order they were written.
    public var replies: [Reply]

    public init(replies: [Reply]) {
        self.replies = replies
    }

    public var total: TokenUsage { replies.reduce(TokenUsage()) { $0 + $1.usage } }

    /// The totals by the model that wrote the replies.
    public var byModel: [String?: TokenUsage] {
        replies.reduce(into: [:]) { $0[$1.model] = ($0[$1.model] ?? TokenUsage()) + $1.usage }
    }

    /// The most context any one reply read.
    public var largestContext: Int { replies.map(\.usage.context).max() ?? 0 }
}

/// One of a transcript's records of a reply. A reply has one for each of its
/// blocks.
struct ReplyRecord {
    /// Whether a subagent wrote it.
    var isSidechain: Bool
    /// When it was written, as the transcript has it: ISO 8601, in UTC.
    var timestamp: String?
    /// Nil when the record does not say all of it, or the reply used nothing.
    var reply: TranscriptTokens.Reply?

    private static let mark = Data("\"assistant\"".utf8)

    /// Nil when the line is not a record of a reply.
    init?(line: Data) {
        // Most lines are not replies; skip them without parsing.
        guard line.range(of: Self.mark) != nil,
            let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            record["type"] as? String == "assistant"
        else { return nil }
        isSidechain = record["isSidechain"] as? Bool == true
        timestamp = record["timestamp"] as? String
        // Without an id there is no telling whether it was counted already.
        guard let message = record["message"] as? [String: Any],
            let id = message["id"] as? String,
            let usage = (message["usage"] as? [String: Any]).flatMap(TokenUsage.init(record:)),
            // Claude Code's own messages, such as an API error's, use nothing.
            usage != TokenUsage()
        else { return }
        reply = .init(id: id, model: message["model"] as? String, usage: usage)
    }
}

/// Reads a transcript as it grows, a little more each time, into
/// `TranscriptTokens`. A session's transcript and a subagent's are read alike.
public struct TokenReader: Sendable {
    public let path: String
    private var lines: TranscriptLines
    private var replies: [TranscriptTokens.Reply] = []
    /// Where each message is in `replies`, by its id.
    private var places: [String: Int] = [:]
    /// Whether the transcript is a subagent's, as its first reply says.
    private var isSubagent: Bool?

    public init(path: String) {
        self.path = path
        lines = TranscriptLines(path: path)
    }

    /// What has been read so far, or nil when no reply could be read.
    public var tokens: TranscriptTokens? {
        replies.isEmpty ? nil : TranscriptTokens(replies: replies)
    }

    /// Reads what the transcript has gained since the last read. A
    /// transcript that shrank was written over, so is read again.
    public mutating func read() {
        if lines.wasWrittenOver { self = TokenReader(path: path) }
        while let next = lines.next() { next.forEach { note($0) } }
    }

    /// Reads part of a transcript, which goes on from the last part.
    mutating func read(_ data: Data) {
        lines.lines(adding: data).forEach { note($0) }
    }

    /// Takes in one line of a transcript.
    mutating func note(_ line: Data) {
        guard let record = ReplyRecord(line: line) else { return }
        // Should a session's transcript hold a subagent's replies, they are
        // the subagent's use and not the session's.
        if isSubagent == nil { isSubagent = record.isSidechain }
        guard record.isSidechain == isSubagent, let reply = record.reply else { return }
        // A reply comes as a record for each block, each with the reply's
        // usage. When they differ the larger counts are the reply's: one cut
        // off can end in a record of zeros.
        if let place = places[reply.id] {
            replies[place].usage = replies[place].usage.largest(reply.usage)
        } else {
            places[reply.id] = replies.count
            replies.append(reply)
        }
    }
}
