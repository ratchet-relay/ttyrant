import Accounts
import Foundation
import os
import Testing
@testable import TTYrantUI

/// A Keychain in memory.
private final class MemoryVault: AccountVault {
    private let data: OSAllocatedUnfairLock<Data?>
    init(_ text: String? = nil) { data = OSAllocatedUnfairLock(initialState: text.map { Data($0.utf8) }) }
    func read() throws -> Data? { data.withLock { $0 } }
    func write(_ new: Data?) throws { data.withLock { $0 = new } }
}

/// GitHub itself is a port nobody listens on; `AccountsTests` has one that answers.
///
/// No time limit: every UI test waits its turn on the main thread, which on a
/// busy machine takes longer than a minute for tests that need no time themselves.
@MainActor
struct AccountStoreTests {
    private static let nowhere = URL(string: "http://127.0.0.1:1")!
    private static let signedIn = #"{"version":1,"login":"octocat","scopes":["repo"],"token":"t"}"#

    private func store(
        _ vault: MemoryVault = MemoryVault(), secret: String = "s", open: @escaping @Sendable (URL) async -> Bool = { _ in true }
    ) -> AccountStore {
        let app = GitHubApp(id: "id", secret: secret, site: Self.nowhere, api: Self.nowhere)
        return AccountStore(account: GitHubAccount(app: app, vault: vault, open: open))
    }

    @Test func beingOfflineIsAProblemAndNotASignOut() async {
        let store = store(MemoryVault(Self.signedIn))
        #expect(store.gitHub == nil)
        await store.check()
        #expect(store.gitHub == .signedIn(login: "octocat", .allRepositories))
        #expect(store.problem == "GitHub could not be reached.")
        #expect(store.work == nil)
    }

    @Test func refusalInTheBrowserIsSaid() async {
        let store = store { page in
            let asked = URLComponents(url: page, resolvingAgainstBaseURL: false)!.queryItems!
            func value(_ name: String) -> String { asked.first { $0.name == name }!.value! }
            let back = URL(string: "\(value("redirect_uri"))?error=access_denied&state=\(value("state"))")!
            Task { _ = try? await URLSession(configuration: .ephemeral).data(from: back) }
            return true
        }
        var returned = false
        store.onSignedIn = { _ in returned = true }
        await store.signIn(.allRepositories)
        #expect(store.gitHub == .signedOut)
        #expect(store.problem == "TTYrant was not approved on GitHub.")
        #expect(!returned)
    }

    @Test func cancelingSaysNothing() async {
        let opened = AsyncStream<Void>.makeStream()
        let store = store { _ in
            opened.continuation.yield()
            return true
        }
        let signIn = Task { await store.signIn(.allRepositories) }
        for await _ in opened.stream { break }
        #expect(store.work == .signingIn)
        await store.cancelSignIn()
        await signIn.value
        #expect(store.work == nil)
        #expect(store.problem == nil)
    }

    /// The one it took the place of ends too, and must not end its row.
    @Test func secondSignInKeepsTheRowBusy() async {
        let opened = AsyncStream<Void>.makeStream()
        let store = store { _ in
            opened.continuation.yield()
            return true
        }
        var pages = opened.stream.makeAsyncIterator()
        let first = Task { await store.signIn(.allRepositories) }
        await pages.next()
        let second = Task { await store.signIn(.publicRepositories) }
        await pages.next()
        await first.value
        #expect(store.work == .signingIn)
        await store.cancelSignIn()
        await second.value
        #expect(store.work == nil)
    }

    @Test func signingOutWorksOffline() async throws {
        let vault = MemoryVault(Self.signedIn)
        let store = store(vault)
        await store.check()
        await store.signOut()
        #expect(store.gitHub == .signedOut)
        #expect(store.problem == nil)
        #expect(try vault.read() == nil)
    }

    @Test func buildWithoutTheSecretCannotSignIn() async {
        let store = store(secret: "")
        #expect(!store.canSignIn)
        await store.check()
        #expect(store.gitHub == .signedOut)
        #expect(store.problem == nil)
    }
}
