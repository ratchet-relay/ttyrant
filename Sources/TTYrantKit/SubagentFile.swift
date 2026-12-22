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
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !id.isEmpty, id.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let folder = URL(fileURLWithPath: transcript).deletingPathExtension().appendingPathComponent("subagents")
        let name = "agent-\(id).meta.json"
        if let data = try? Data(contentsOf: folder.appendingPathComponent(name)) {
            self.init(data: data)
            return
        }
        let workflows = folder.appendingPathComponent("workflows")
        let runs = (try? FileManager.default.contentsOfDirectory(at: workflows, includingPropertiesForKeys: nil)) ?? []
        for run in runs {
            if let data = try? Data(contentsOf: run.appendingPathComponent(name)) {
                self.init(data: data)
                return
            }
        }
        return nil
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
