import Accounts
import AppKit
import Foundation
import Testing
@testable import TTYrantUI

private struct EmptyVault: AccountVault {
    func read() throws -> Data? { nil }
    func write(_ data: Data?) throws {}
}

@MainActor
final class WelcomeTests {
    private let suite = "ttyrant-welcome-\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private var isClear = true
    private let host = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)

    init() {
        host.isReleasedWhenClosed = false
        host.orderFront(nil)
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    /// The welcome of a launch, with nothing left of an earlier one but what was saved.
    private func launch(secret: String = "s") -> Welcome {
        let nowhere = URL(string: "http://127.0.0.1:1")!
        let app = GitHubApp(id: "id", secret: secret, site: nowhere, api: nowhere)
        let accounts = AccountStore(account: GitHubAccount(app: app, vault: EmptyVault()) { _ in true })
        let welcome = Welcome(
            defaults: defaults, accounts: accounts, agents: AgentStore(), host: { [weak self] in self.flatMap { $0.isClear ? $0.host : nil } })
        welcome.start(every: 0.01)
        return welcome
    }

    private func opens(_ welcome: Welcome) async throws -> Bool {
        for _ in 0..<500 where !welcome.isOpen { try await Task.sleep(for: .milliseconds(10)) }
        return welcome.isOpen
    }

    private func closes(_ welcome: Welcome) async throws -> Bool {
        for _ in 0..<500 where welcome.isOpen { try await Task.sleep(for: .milliseconds(10)) }
        return !welcome.isOpen
    }

    private func staysClosed(_ welcome: Welcome) async throws -> Bool {
        try await Task.sleep(for: .milliseconds(200))
        return !welcome.isOpen
    }

    @Test func firstLaunchShowsItAndTheSecondDoesNot() async throws {
        let first = launch()
        #expect(try await opens(first))
        var closed = 0
        first.onClose = { closed += 1 }
        #expect(host.attachedSheet === first.window)
        first.close()
        #expect(try await closes(first))
        #expect(closed == 1)
        #expect(!first.bringForward())
        first.start(every: 0.01)
        #expect(try await staysClosed(first))
        #expect(try await staysClosed(launch()))
    }

    @Test func updateFromAVersionWithoutItShowsIt() async throws {
        // What an earlier version leaves behind.
        defaults.set(["git"], forKey: "panelsOff")
        let welcome = launch()
        #expect(try await opens(welcome))
        welcome.close()
    }

    /// Nothing gets to run at a crash, so it must be saved while it is open.
    @Test func crashWhileItIsOpenDoesNotBringItBack() async throws {
        let crashed = launch()
        #expect(try await opens(crashed))
        #expect(try await staysClosed(launch()))
        crashed.close()
    }

    /// GitHub's words are for whoever builds TTYrant, not for whoever is welcomed.
    @Test func gitHubsOwnWordsAreNotShown() {
        let words = "The client_id and/or client_secret passed are incorrect."
        #expect(!WelcomeView.explanation(of: .gitHub(words)).contains("client"))
        #expect(WelcomeView.explanation(of: .refused) == AccountError.refused.localizedDescription)
    }

    @Test func waitsForAnotherDialogAndIsNotSeenUntilThen() async throws {
        isClear = false
        let welcome = launch()
        #expect(try await staysClosed(welcome))
        #expect(!defaults.bool(forKey: Welcome.seenKey))
        isClear = true
        #expect(try await opens(welcome))
        welcome.close()
    }

    @Test func buildThatCannotSignInLeavesItToOneThatCan() async throws {
        #expect(try await staysClosed(launch(secret: "")))
        let welcome = launch()
        #expect(try await opens(welcome))
        welcome.close()
    }
}
