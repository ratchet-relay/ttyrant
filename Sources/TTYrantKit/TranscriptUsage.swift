import Foundation

/// What a Claude session's transcript says of its latest reply: the model
/// that wrote it and how much of the context it had read by then. The hooks
/// do not report how full the context is; the transcript they name does.
/// It also gives the session's name.
public struct TranscriptUsage: Equatable, Sendable {
    /// The model's id, such as `claude-opus-5-5`.
    public var model: String?
    /// The tokens the latest request put in the context: new, written to the
    /// cache and read from it. Zero when no reply was found.
    public var tokens: Int
    /// When that reply was written.
    public var replied: Date?
    /// The name the user gave the session with `/rename`, else the one
    /// Claude made up for it. Claude writes both again and again as the
    /// session goes on, so the end of the transcript has them.
    public var sessionName: String?

    /// How much of the end of a transcript is read. A reply's record is
    /// small, but a tool's result before it can be a whole file.
    static let tailLength = 1 << 20

    /// The window to assume for a session whose hooks did not give one.
    public static let defaultWindow = 200_000
    public static let largeWindow = 1_000_000

    public init(model: String?, tokens: Int, replied: Date? = nil, sessionName: String? = nil) {
        self.model = model
        self.tokens = tokens
        self.replied = replied
        self.sessionName = sessionName
    }

    /// Reads the end of the transcript at `path`.
    public init?(path: String) {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        try? file.seek(toOffset: size > UInt64(Self.tailLength) ? size - UInt64(Self.tailLength) : 0)
        guard let data = try? file.readToEnd() else { return nil }
        self.init(tail: data)
    }

    private static let marks = ["\"assistant\"", "\"custom-title\"", "\"ai-title\""].map { Data($0.utf8) }

    /// Finds the session's latest reply and latest names in the last lines
    /// of a transcript. A subagent's replies are its own context, not the
    /// session's.
    public init?(tail: Data) {
        var reply: (model: String?, tokens: Int, date: Date?)?
        var customTitle: String?
        var aiTitle: String?
        for line in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            if reply != nil, customTitle != nil, aiTitle != nil { break }
            // Most lines are none of these; skip them without parsing.
            guard Self.marks.contains(where: { line.range(of: $0) != nil }),
                let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            switch record["type"] as? String {
            case "custom-title" where customTitle == nil:
                customTitle = Self.name(record["customTitle"])
            case "ai-title" where aiTitle == nil:
                aiTitle = Self.name(record["aiTitle"])
            case "assistant" where reply == nil && record["isSidechain"] as? Bool != true:
                guard let message = record["message"] as? [String: Any],
                    let usage = message["usage"] as? [String: Any]
                else { continue }
                let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                    .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
                if tokens > 0 { reply = (message["model"] as? String, tokens, SubagentReader.date(record["timestamp"])) }
            default:
                continue
            }
        }
        let name = customTitle ?? aiTitle
        guard reply != nil || name != nil else { return nil }
        self.init(model: reply?.model, tokens: reply?.tokens ?? 0, replied: reply?.date, sessionName: name)
    }

    private static func name(_ value: Any?) -> String? {
        let name = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    /// The share of a window the tokens fill, in percent.
    public func percent(ofWindow window: Int?) -> Double {
        // More than the usual window holds means the larger one is in use.
        let assumed = tokens > Self.defaultWindow ? Self.largeWindow : Self.defaultWindow
        let window = window.flatMap { $0 > 0 ? $0 : nil } ?? assumed
        return min(100, Double(tokens) / Double(window) * 100)
    }
}

public enum ModelName {
    /// Ends the id of a model used with the large context window.
    static let largeWindowMark = "[1m]"

    /// A model's name as people say it, from its id: `claude-opus-5-5` is
    /// `Opus 5.5`, and a dated id loses its date, as one for the large window
    /// loses its mark. A name that is not an id is left as it is.
    public static func display(_ id: String) -> String {
        let id = id.hasSuffix(largeWindowMark) ? String(id.dropLast(largeWindowMark.count)) : id
        guard id.hasPrefix("claude-") else { return id }
        var words: [String] = []
        var version: [String] = []
        for part in id.dropFirst("claude-".count).split(separator: "-") {
            if part.allSatisfy(\.isNumber) {
                // Eight digits are a release date.
                if part.count < 8 { version.append(String(part)) }
            } else {
                words.append(part.prefix(1).uppercased() + part.dropFirst())
            }
        }
        if !version.isEmpty { words.append(version.joined(separator: ".")) }
        return words.isEmpty ? id : words.joined(separator: " ")
    }
}
