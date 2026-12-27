import PluginKit

/// A plugin asked for its pull requests. Most of what it knows it tells
/// unasked, in updates; this is for what the user wants to know now.
public struct PullSource: Sendable {
    public static let role = PluginRole.pulls.rawValue
    static let refresh = PluginMethod(role: role, name: "refresh")

    private let supervisor: PluginSupervisor

    /// Nil for a plugin that has no pull requests.
    public init?(_ supervisor: PluginSupervisor) {
        guard supervisor.plugin.manifest.declares(nil, for: Self.role) else { return nil }
        self.supervisor = supervisor
    }

    /// Looks at all the pull requests of an agent, as the context names it,
    /// and returns once the platform was asked about them. How they stand
    /// comes before that, in updates.
    public func refresh(agent: String) async throws {
        _ = try await supervisor.call(Self.refresh, ["agent": .string(agent)])
    }
}
