import Foundation

/// What Claude's own file on a subagent says of it: what it was started for
/// and the model it runs on, which the hooks do not say. The file is
/// `agent-<id>.meta.json`, in the `subagents` folder beside the session's
/// transcript. A subagent of a subagent has its file there too; a
/// workflow's agents have theirs in `subagents/workflows/<run>`.
public struct SubagentFile: Equatable, Sendable {
    public var description: String?
    /// The model's name, such as `Opus 5.5`. Nil when it is the session's.
    public var model: String?
    /// It runs on whatever model the session does, as a fork does.
    public var inheritsModel = false

    /// Finds and reads the file on a subagent of the session whose
    /// transcript is at `transcript`; nil when it cannot be read.
    public init?(subagent id: String, transcript: String) {
        guard let file = Self.find("agent-\(id).meta.json", subagent: id, transcript: transcript),
            let data = try? Data(contentsOf: file)
        else { return nil }
        self.init(data: data)
    }

    /// Where the subagent's own transcript is, which sits beside the file
    /// on it; nil when there is none.
    public static func transcript(subagent id: String, transcript: String) -> String? {
        find("agent-\(id).jsonl", subagent: id, transcript: transcript)?.path
    }

    /// One of the files Claude keeps on a subagent, where it is.
    private static func find(_ name: String, subagent id: String, transcript: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !id.isEmpty, id.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let folder = URL(fileURLWithPath: transcript).deletingPathExtension().appendingPathComponent("subagents")
        let workflows = folder.appendingPathComponent("workflows")
        let runs = (try? FileManager.default.contentsOfDirectory(at: workflows, includingPropertiesForKeys: nil)) ?? []
        return ([folder] + runs).map { $0.appendingPathComponent(name) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public init?(data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func text(_ key: String) -> String? {
            let value = (json[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        description = text("description")
        let model = text("model")
        inheritsModel = model == "inherit"
        self.model = inheritsModel ? nil : model.map(ModelName.display)
    }
}
