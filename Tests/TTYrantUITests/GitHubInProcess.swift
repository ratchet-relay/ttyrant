import Foundation
import GitHubAPI
import PluginKit
@testable import github
@testable import TTYrantUI

/// The GitHub plugin's own code, with a store in place of the app: what
/// passes between them is what would, but for the process and its pipes.
@MainActor
final class GitHubInProcess {
    private enum Input {
        case event(PluginEvent), context(PluginContext), accounts
        case check(agent: String, CheckedContinuation<Void, Never>)
    }

    private let inputs: AsyncStream<Input>.Continuation
    private let updates: AsyncStream<PluginUpdate>.Continuation

    fileprivate init(
        _ store: AgentStore, _ client: GitHubClient, _ pace: PullRequestMonitor.Pace, _ lack: @escaping @Sendable () -> GitHubAccess.Lack?
    ) {
        let (stream, inputs) = AsyncStream.makeStream(of: Input.self)
        let (news, updates) = AsyncStream.makeStream(of: PluginUpdate.self)
        (self.inputs, self.updates) = (inputs, updates)
        let desk = PullRequestDesk(client: client, rules: .init(pace: pace), lack: lack) { updates.yield($0) }
        Task.detached {
            for await input in stream {
                switch input {
                case .event(let event): await desk.take(event)
                case .context(let context): await desk.take(context)
                case .accounts: await desk.accountsChanged()
                case .check(let agent, let done):
                    Task {
                        try? await desk.check(agent: agent)
                        done.resume()
                    }
                }
            }
        }
        Task { [weak store] in
            for await update in news { try? store?.take(update, from: "github", name: "GitHub") }
        }
        store.feed.onEvent = { inputs.yield(.event($0)) }
        store.feed.onContext = { context, _ in inputs.yield(.context(context)) }
        store.refreshPulls = { agent in await withCheckedContinuation { inputs.yield(.check(agent: agent, $0)) } }
        store.set(pullPlugins: ["github"])
        // In front, whatever the tests run beside.
        store.isInFront(true)
    }

    /// As the plugin hears from its own account that the sign-in is another now.
    func signInChanged() { inputs.yield(.accounts) }

    struct Weak {
        weak var plugin: GitHubInProcess?
    }
    /// The one each store is connected to, by the store.
    static var connected: [ObjectIdentifier: Weak] = [:]

    deinit {
        inputs.finish()
        updates.finish()
    }
}

extension AgentStore {
    /// Has the plugin keep up with this store's pull requests. `change` is for
    /// a pace other than the usual one, which gathers only for a moment here.
    /// `lack` is what the sign-in says of why there is no token.
    @discardableResult
    func connect(
        _ client: GitHubClient, _ change: (inout PullRequestMonitor.Pace) -> Void = { _ in },
        lack: @escaping @Sendable () -> GitHubAccess.Lack? = { nil }
    ) -> GitHubInProcess {
        var pace = PullRequestMonitor.Pace()
        pace.gathering = 0.1
        change(&pace)
        let made = GitHubInProcess(self, client, pace, lack)
        // For as long as the store is there.
        let refresh = refreshPulls
        refreshPulls = { agent in
            _ = made
            await refresh(agent)
        }
        GitHubInProcess.connected[ObjectIdentifier(self)] = .init(plugin: made)
        return made
    }

    /// As the plugin hears that its sign-in is another now.
    func signInChanged() { GitHubInProcess.connected[ObjectIdentifier(self)]?.plugin?.signInChanged() }
}
