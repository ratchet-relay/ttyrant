import Accounts
import Foundation
import GitHubAPI
import os
import Testing
import TTYrantKit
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
        _ vault: MemoryVault = MemoryVault(), secret: String = "s", cli: GitHubCLI = GitHubCLI(places: []),
        open: @escaping @Sendable (URL) async -> Bool = { _ in true }
    ) -> AccountStore {
        let app = GitHubApp(id: "id", secret: secret, site: Self.nowhere, api: Self.nowhere)
        return AccountStore(account: GitHubAccount(app: app, vault: vault, open: open), cli: cli)
    }

    @Test func beingOfflineIsAProblemAndNotASignOut() async {
        let store = store(MemoryVault(Self.signedIn))
        #expect(store.gitHub == nil)
        await store.check()
        #expect(store.gitHub == .signedIn(login: "octocat"))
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
        await store.signIn()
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
        let signIn = Task { await store.signIn() }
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
        let first = Task { await store.signIn() }
        await pages.next()
        let second = Task { await store.signIn() }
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

    /// The GitHub CLI may be signed in to another account.
    @Test func theGitHubCLIsTokenIsOnlyForThoseWhoAreNotSignedIn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("account-gh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("gh")
        try Data("#!/bin/sh\necho from-gh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let cli = GitHubCLI(places: [folder.path])

        let signedIn = store(MemoryVault(Self.signedIn), cli: cli)
        #expect(await signedIn.token() == "t")
        #expect(await signedIn.tokens(withFallback: false) == .init(token: "t"))
        #expect(await signedIn.tokens(withFallback: true) == .init(token: "t", fallback: "from-gh"))
        await signedIn.signOut()
        #expect(await signedIn.token() == "from-gh")
        #expect(await signedIn.tokens(withFallback: true) == .init(token: "from-gh"))
        #expect(await store(MemoryVault(#"{"version":1,"login":"octocat","scopes":["repo"]}"#), cli: cli).token() == nil)
        #expect(await store(MemoryVault(#"{"version":1,"login":"octocat","scopes":["repo"]}"#), cli: cli).tokens(withFallback: true) == nil)
        #expect(await store(MemoryVault("not a sign-in"), cli: cli).token() == nil)
        #expect(await store().token() == nil)
    }

    @Test func tellsOfTheOrganizationsThatKeepTTYrantOut() async {
        let store = store(MemoryVault(Self.signedIn))
        // One can come before the account was read.
        store.note(.init(.approval, organization: "octo", app: "id"))
        await store.check()
        store.note(.init(.approval, organization: "Acme", app: "id"))
        store.note(.init(.singleSignOn, organization: "acme", app: "id"))
        store.note(.init(.approval, organization: "other", app: "178c6fc778ccc68e1d6a"))
        #expect(store.refusals.map(\.organization) == ["acme", "octo"])
        #expect(store.refusals.first?.reason == .singleSignOn)

        // Opening the page checks too, and must not hide them.
        await store.check()
        #expect(store.refusals.count == 2)
        var isAskedAgain = false
        store.onTokenChanged = { isAskedAgain = true }
        await store.checkAgain()
        #expect(store.refusals.isEmpty)
        #expect(isAskedAgain)

        store.note(.init(.approval, organization: "octo", app: "id"))
        await store.signOut()
        #expect(store.refusals.isEmpty)
    }

    @Test func theFallbackIsOfferedOnlyWhereItMatters() {
        #expect(!AccountsPane.showsFallback(isOn: true, isRefused: false, cli: .ready))
        #expect(AccountsPane.showsFallback(isOn: true, isRefused: true, cli: .ready))
        #expect(!AccountsPane.showsFallback(isOn: true, isRefused: true, cli: .missing))
        #expect(AccountsPane.showsFallback(isOn: false, isRefused: false, cli: .missing))
    }

    @Test func saysWhoseSignInIsUsed() async {
        let store = store(MemoryVault(Self.signedIn))
        #expect(store.use(with: .ready) == .init(text: "Unknown"))
        await store.check()
        #expect(store.use(with: .ready) == .init(text: "Signed in as octocat"))
        await store.signOut()
        #expect(store.use(with: .ready) == .init(text: "Uses the GitHub CLI's sign-in", needsSignIn: true))
        #expect(store.use(with: .signedOut) == .init(text: "Not signed in", needsSignIn: true))
        let expired = self.store(MemoryVault(#"{"version":1,"login":"octocat","scopes":["repo"]}"#))
        await expired.check()
        #expect(expired.use(with: .ready).isProblem)
        #expect(expired.use(with: .ready).needsSignIn)
    }

    @Test func aNewTokenIsTold() async {
        let store = store(MemoryVault(Self.signedIn))
        _ = await store.token()
        await withCheckedContinuation { told in
            var isTold = false
            store.onTokenChanged = {
                if !isTold { told.resume() }
                isTold = true
            }
            Task { await store.signOut() }
        }
    }

    @Test func buildWithoutTheSecretCannotSignIn() async {
        let store = store(secret: "")
        #expect(!store.canSignIn)
        await store.check()
        #expect(store.gitHub == .signedOut)
        #expect(store.problem == nil)
    }
}
