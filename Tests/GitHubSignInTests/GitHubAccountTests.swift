import Foundation
import Testing
import os

@testable import github

private func query(_ page: URL) -> [String: String] {
    let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
}

/// Goes back to the app as the browser would. Gives the status of the page.
@discardableResult
private func visit(_ page: URL, _ answer: String, path: String? = nil) async throws -> Int {
    var address = URLComponents(string: query(page)["redirect_uri"]!)!
    address.percentEncodedQuery = answer
    if let path { address.path = path }
    let (_, response) = try await URLSession(configuration: .ephemeral).data(from: address.url!)
    return (response as! HTTPURLResponse).statusCode
}

/// A browser whose user approves.
private let approves: @Sendable (URL) async -> Bool = { page in
    _ = Task { try await visit(page, "code=c0de&state=\(query(page)["state"]!)") }
    return true
}

private let nobody: @Sendable (URL) async -> Bool = { _ in true }

private let start = Date(timeIntervalSince1970: 1_800_000_000)

/// How long the account waits before it tries a save again. Not a closure of its own in `account`,
/// so that the one that trails a call is still the browser.
private struct Pause: Sendable {
    var wait: @Sendable (TimeInterval) async -> Void

    /// Never comes back: a save that failed is tried again only when a token is asked for.
    static let never = Pause { _ in try? await Task.sleep(for: .seconds(3600)) }
}

private func account(
    _ gitHub: FakeGitHub, _ vault: FakeVault = FakeVault(), file: GitHubUserFile = userFile(), patience: TimeInterval = 20,
    at time: Date = start, pause: Pause = .never,
    open: @escaping @Sendable (URL) async -> Bool = approves
) -> GitHubAccount {
    GitHubAccount(
        app: gitHub.app, vault: vault, file: file, configuration: FakeGitHub.configuration, patience: patience,
        now: { time }, pause: pause.wait, open: open)
}

/// The same account at the next launch.
private func relaunched(_ gitHub: FakeGitHub, _ vault: FakeVault, file: GitHubUserFile) -> GitHubAccount {
    account(gitHub, vault, file: file)
}

/// Signed in with `token1`, which has `life` seconds left.
private func signedIn(life: TimeInterval?) -> FakeVault {
    FakeVault(
        GitHubSignIn(
            login: "octocat", scopes: ["repo"], token: "token1", expires: life.map(start.addingTimeInterval),
            renewal: life == nil ? nil : "renewal1"))
}

@Suite(.timeLimit(.minutes(1)))
struct GitHubSignInTests {
    @Test func signsInThroughTheBrowser() async throws {
        let gitHub = FakeGitHub()
        let vault = FakeVault()
        let shown = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let account = account(gitHub, vault) { page in
            shown.withLock { $0 = page }
            return await approves(page)
        }
        #expect(try await account.signIn() == .signedIn(login: "octocat"))

        let asked = query(try #require(shown.withLock { $0 }))
        #expect(asked["scope"] == "repo offline_access")
        #expect(asked["code_challenge_method"] == "S256")
        #expect(asked["redirect_uri"]?.wholeMatch(of: /http:\/\/127\.0\.0\.1:\d+\/callback/) != nil)
        let turnedIn = try #require(gitHub.requests(to: "/login/oauth/access_token").first)
        #expect(turnedIn["code"] == "c0de")
        #expect(turnedIn["client_secret"] == "s&cret")
        #expect(turnedIn["redirect_uri"] == asked["redirect_uri"])
        let verifier = try #require(turnedIn["code_verifier"])
        #expect(OneTimeCode.challenge(for: verifier) == asked["code_challenge"])

        #expect(try await account.token() == "token1")
        #expect(vault.signIn?.renewal == "renewal1")
        #expect(vault.signIn?.expires == start.addingTimeInterval(28800))
        // The next launch.
        #expect(try await reopened(gitHub, vault).token() == "token1")
    }

    private func reopened(_ gitHub: FakeGitHub, _ vault: FakeVault) -> GitHubAccount {
        account(gitHub, vault, open: nobody)
    }

    /// From RFC 7636, appendix B.
    @Test func challengeIsTheOneOfTheStandard() {
        #expect(
            OneTimeCode.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(OneTimeCode().verifier.count == 43)
        #expect(OneTimeCode().state != OneTimeCode().state)
    }

    /// What another page or program sends neither signs anybody in nor ends the sign-in.
    @Test func answersToOthersAreTurnedAway() async throws {
        let gitHub = FakeGitHub()
        let statuses = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let account = account(gitHub) { page in
            _ = Task {
                let state = query(page)["state"]!
                for (answer, path) in [
                    ("code=evil&state=wrong", nil), ("code=evil", nil), ("error=access_denied&state=wrong", nil),
                    ("code=evil&state=\(state)", "/other"), ("code=evil&state=wrong&state=\(state)", nil),
                    ("code=a&code=b&state=\(state)", nil),
                ] as [(String, String?)] {
                    let status = try await visit(page, answer, path: path)
                    statuses.withLock { $0.append(status) }
                }
                try await visit(page, "code=c0de&state=\(state)")
            }
            return true
        }
        try await account.signIn()
        #expect(statuses.withLock { $0 } == Array(repeating: 404, count: 6))
        #expect(gitHub.requests(to: "/login/oauth/access_token").map { $0["code"] } == ["c0de"])
    }

    @Test func refusalInTheBrowser() async throws {
        let gitHub = FakeGitHub()
        let account = account(gitHub) { page in
            _ = Task { try await visit(page, "error=access_denied&state=\(query(page)["state"]!)") }
            return true
        }
        await #expect(throws: AccountError.refused) { try await account.signIn() }
        #expect(gitHub.requests.isEmpty)
        #expect(try await account.known() == .signedOut)
    }

    @Test func gitHubsOwnWordsWhenItWillNot() async throws {
        let gitHub = FakeGitHub { _ in
            .json("{\"error\":\"unverified_user_email\",\"error_description\":\"The user must have a verified primary email.\"}")
        }
        await #expect(throws: AccountError.gitHub("The user must have a verified primary email.")) {
            try await account(gitHub).signIn()
        }
    }

    @Test func nobodyAnswers() async throws {
        let page = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let account = account(FakeGitHub(), patience: 0.2) { shown in
            page.withLock { $0 = shown }
            return true
        }
        await #expect(throws: AccountError.timedOut) { try await account.signIn() }
        // The port is closed.
        let gone = try #require(page.withLock { $0 })
        let state = try #require(query(gone)["state"])
        await #expect(throws: URLError.self) { try await visit(gone, "code=c0de&state=\(state)") }
    }

    @Test func browserThatDoesNotOpen() async throws {
        await #expect(throws: AccountError.browserDidNotOpen) {
            try await account(FakeGitHub()) { _ in false }.signIn()
        }
    }

    @Test func buildWithoutTheSecret() async throws {
        var app = FakeGitHub().app
        app.secret = ""
        let account = GitHubAccount(app: app, vault: FakeVault(), file: userFile(nil), open: approves)
        await #expect(throws: AccountError.notInThisBuild) { try await account.signIn() }
    }

    /// A second click starts over, and the first page is of no use any more.
    @Test func secondSignInTakesTheFirstsPlace() async throws {
        let gitHub = FakeGitHub()
        let opened = AsyncStream<Void>.makeStream()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let account = account(gitHub) { page in
            opened.continuation.yield()
            let number = count.withLock { $0 += 1; return $0 }
            return number == 1 ? true : await approves(page)
        }
        let first = Task { try await account.signIn() }
        for await _ in opened.stream { break }
        #expect(try await account.signIn() == .signedIn(login: "octocat"))
        await #expect(throws: AccountError.canceled) { try await first.value }
        #expect(try await account.token() == "token1")
    }

    @Test func canceling() async throws {
        let opened = AsyncStream<Void>.makeStream()
        let account = account(FakeGitHub(), signedIn(life: 5000)) { _ in
            opened.continuation.yield()
            return true
        }
        let signIn = Task { try await account.signIn() }
        for await _ in opened.stream { break }
        await account.cancelSignIn()
        await #expect(throws: AccountError.canceled) { try await signIn.value }
        // The one before is untouched.
        #expect(try await account.token() == "token1")
    }

    /// Browsers connect ahead of time and leave it at that.
    @Test func idleConnectionsDoNotHoldItUp() async throws {
        let account = account(FakeGitHub()) { page in
            let port = UInt16(URLComponents(string: query(page)["redirect_uri"]!)!.port!)
            for _ in 0..<5 {
                let idle = socket(AF_INET, SOCK_STREAM, 0)
                var place = sockaddr_in()
                place.sin_family = sa_family_t(AF_INET)
                place.sin_port = port.bigEndian
                place.sin_addr.s_addr = inet_addr("127.0.0.1")
                _ = withUnsafePointer(to: &place) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(idle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                _ = Task {
                    try await Task.sleep(for: .seconds(5))
                    close(idle)
                }
            }
            return await approves(page)
        }
        #expect(try await account.signIn() == .signedIn(login: "octocat"))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct GitHubTokenTests {
    @Test func freshTokenIsGivenWithoutAsking() async throws {
        let gitHub = FakeGitHub()
        #expect(try await account(gitHub, signedIn(life: 5000)).token() == "token1")
        #expect(try await account(gitHub, signedIn(life: nil)).token() == "token1")
        #expect(gitHub.requests.isEmpty)
    }

    /// A renewal token works once, so ten who need a token make one renewal, saved before they get it.
    @Test func renewsOnceForAll() async throws {
        let gitHub = FakeGitHub { _ in .tokens(2, delay: 0.1) }
        let vault = signedIn(life: 60)
        let account = account(gitHub, vault)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    let token = try await account.token()
                    #expect(token == "token2")
                    #expect(vault.signIn?.renewal == "renewal2")
                }
            }
            try await group.waitForAll()
        }
        #expect(gitHub.requests.count == 1)
        #expect(gitHub.requests.first?["refresh_token"] == "renewal1")
        #expect(vault.reads == 1)
    }

    /// The one who asked gives up; the new tokens are kept all the same.
    @Test func canceledCallerDoesNotLoseTheRenewal() async throws {
        let gitHub = FakeGitHub { _ in .tokens(2, delay: 0.3) }
        let vault = signedIn(life: 60)
        let account = account(gitHub, vault)
        let caller = Task { try await account.token() }
        while gitHub.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        caller.cancel()
        _ = await caller.result
        #expect(try await account.token() == "token2")
        #expect(gitHub.requests.count == 1)
        #expect(vault.signIn?.token == "token2")
    }

    @Test func offlineNeverSignsOut() async throws {
        let gitHub = FakeGitHub { _ in .offline }
        // Nearly up, and still good.
        #expect(try await account(gitHub, signedIn(life: 60)).token() == "token1")
        let vault = signedIn(life: -60)
        let account = account(gitHub, vault)
        await #expect(throws: AccountError.unreachable) { try await account.token() }
        gitHub.answer { _ in .json("<html>", status: 502) }
        await #expect(throws: AccountError.unreachable) { try await account.token() }
        #expect(vault.signIn?.renewal == "renewal1")
        gitHub.answer { _ in .tokens(2) }
        #expect(try await account.token() == "token2")
    }

    @Test func renewalThatGitHubRefuses() async throws {
        let gitHub = FakeGitHub { _ in .json("{\"error\":\"bad_refresh_token\"}") }
        let vault = signedIn(life: -60)
        let file = userFile()
        let account = account(gitHub, vault, file: file)
        await #expect(throws: AccountError.expired) { try await account.token() }
        #expect(try await account.known() == .expired(login: "octocat"))
        await #expect(throws: AccountError.expired) { try await account.token() }
        #expect(gitHub.requests.count == 1)
        // Nothing of it is kept as a sign-in: only who has to sign in again.
        #expect(vault.data == nil)
        #expect(file.read() == GitHubUser(login: "octocat", id: 583231, expired: true))
        // The next launch.
        #expect(try await relaunched(gitHub, vault, file: file).known() == .expired(login: "octocat"))
    }

    @Test func changesNobodyAskedForAreTold() async throws {
        let told = OSAllocatedUnfairLock(initialState: 0)
        let gitHub = FakeGitHub { _ in .tokens(2) }
        let account = account(gitHub, signedIn(life: 60))
        _ = try await account.known()
        await account.onChange { told.withLock { $0 += 1 } }
        // The user sees nothing of a renewal, but the old token is dead.
        _ = try await account.token()
        #expect(told.withLock { $0 } == 1)
        _ = try await account.token()
        #expect(told.withLock { $0 } == 1)
        gitHub.answer { _ in .json("{\"error\":\"bad_refresh_token\"}") }
        _ = try? await account.token(insteadOf: "token2")
        #expect(told.withLock { $0 } == 2)
        try await account.signOut()
        #expect(told.withLock { $0 } == 3)
    }

    @Test func revokedOnGitHub() async throws {
        let gitHub = FakeGitHub { $0.path == "/user" ? .json("{}", status: 401) : .json("{\"error\":\"bad_refresh_token\"}") }
        #expect(try await account(gitHub, signedIn(life: 5000)).check() == .expired(login: "octocat"))
        #expect(try await account(gitHub, signedIn(life: nil)).check() == .expired(login: "octocat"))
    }

    /// Two calls were refused with the same token: the second gets what the first renewed.
    @Test func refusedTokenIsRenewedOnce() async throws {
        let gitHub = FakeGitHub { _ in .tokens(2) }
        let account = account(gitHub, signedIn(life: 5000))
        #expect(try await account.token(insteadOf: "token1") == "token2")
        #expect(try await account.token(insteadOf: "token1") == "token2")
        #expect(gitHub.requests.count == 1)
    }

    @Test func checkTakesTheNewName() async throws {
        let gitHub = FakeGitHub { _ in .init(headers: ["X-OAuth-Scopes": "public_repo"], body: "{\"login\":\"renamed\"}") }
        let vault = signedIn(life: 5000)
        #expect(try await account(gitHub, vault).check() == .signedIn(login: "renamed"))
        #expect(vault.signIn?.login == "renamed")
        #expect(gitHub.requests.first?.headers["Authorization"] == "Bearer token1")
    }

    @Test func signingOut() async throws {
        let gitHub = FakeGitHub { _ in .offline }
        let vault = signedIn(life: 5000)
        let account = account(gitHub, vault)
        try await account.signOut()
        #expect(vault.data == nil)
        #expect(try await account.known() == .signedOut)
        await #expect(throws: AccountError.signedOut) { try await account.token() }
        let told = try #require(gitHub.requests(to: "/applications/id/token").first)
        #expect(told.method == "DELETE" && told.body == "{\"access_token\":\"token1\"}")
    }

    /// The renewal's answer comes after the user signed out: it must not sign them in again.
    @Test func signingOutDuringARenewal() async throws {
        let gitHub = FakeGitHub { $0.method == "POST" ? .tokens(2, delay: 0.3) : .json("") }
        let vault = signedIn(life: -60)
        let account = account(gitHub, vault)
        let caller = Task { try await account.token() }
        while gitHub.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await account.signOut()
        await #expect(throws: AccountError.canceled) { try await caller.value }
        #expect(vault.data == nil)
        #expect(try await account.known() == .signedOut)
        #expect(gitHub.requests.last?.body.contains("token2") == true)
    }

    /// Whoever asks first after the app has read it gets it, without waiting to be told that the
    /// app has: the account's row is asked for right after a Try Again. That is a change, told once.
    @Test func aSignInTheAppCouldNotReadIsUsedAsSoonAsItCan() async throws {
        let gitHub = FakeGitHub()
        let vault = signedIn(life: 5000)
        vault.refuse(reads: true)
        let account = account(gitHub, vault)
        let told = OSAllocatedUnfairLock(initialState: 0)
        await account.onChange { told.withLock { $0 += 1 } }
        for _ in 0..<3 { await #expect(throws: AccountError.unreadable) { try await account.token() } }
        #expect(told.withLock { $0 } == 0)
        vault.refuse()
        #expect(try await account.check() == .signedIn(login: "octocat"))
        #expect(told.withLock { $0 } == 1)
        // Read, it is not looked for again.
        let reads = vault.reads
        #expect(try await account.token() == "token1")
        #expect(vault.reads == reads && told.withLock { $0 } == 1)
    }

    /// The old pair is dead, so the new one is used, and saved when it can be.
    @Test func renewalThatCouldNotBeSaved() async throws {
        let gitHub = FakeGitHub { _ in .tokens(2) }
        let vault = signedIn(life: 60)
        vault.refuse(writes: true)
        let account = account(gitHub, vault)
        #expect(try await account.token() == "token2")
        #expect(vault.signIn?.token == "token1")
        vault.refuse()
        #expect(try await account.token() == "token2")
        #expect(vault.signIn?.token == "token2")
    }

    @Test func signOutTheKeychainRefusesSaysSo() async throws {
        let vault = signedIn(life: 5000)
        vault.refuse(writes: true)
        await #expect(throws: AccountError.notRemoved) { try await account(FakeGitHub(), vault).signOut() }
    }

    @Test func newerFormatIsLeftAlone() async throws {
        let vault = FakeVault()
        let newer = Data("{\"version\":2,\"login\":\"octocat\",\"scopes\":[]}".utf8)
        vault.put(newer)
        await #expect(throws: AccountError.unreadable) { try await account(FakeGitHub(), vault).token() }
        #expect(vault.data == newer)
    }

    /// A redirect would take the client secret and the renewal token along.
    @Test func redirectsAreNotFollowed() async throws {
        let elsewhere = FakeGitHub { _ in .tokens(2) }
        let gitHub = FakeGitHub { _ in .init(status: 307, headers: ["Location": elsewhere.app.site.absoluteString]) }
        await #expect(throws: AccountError.unreachable) { try await account(gitHub, signedIn(life: -60)).token() }
        #expect(gitHub.requests.count == 1)
        #expect(elsewhere.requests.isEmpty)
    }
}
