import Foundation
import PluginKit
import Testing
import os

@testable import github

private let start = Date(timeIntervalSince1970: 1_800_000_000)

/// Which sign-in GitHub is asked with, row by row of the table at `GitHubAccess`. The GitHub CLI is a
/// script in a folder of the test's, and GitHub is the fake: `/user` says whose a token is.
@Suite(.serialized, .timeLimit(.minutes(1)))
final class GitHubAccessTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-access-\(UUID().uuidString)")
    /// The GitHub CLI's token is `cli-<login>`; the plugin's own is octocat's.
    private let gitHub = FakeGitHub { request in
        guard request.path == "/user" else { return .tokens(2) }
        let token = request.headers["Authorization"]?.split(separator: " ").last.map(String.init) ?? ""
        return token == "cli-hubot"
            ? .init(headers: ["X-OAuth-Scopes": "repo"], body: #"{"login":"hubot","id":42}"#) : FakeGitHub.octocat
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A GitHub CLI signed in as `login`; signed out when nil, and not installed when `isInstalled` is false.
    private func cli(_ login: String?, isInstalled: Bool = true) throws -> GitHubCLI {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("gh")
        try? FileManager.default.removeItem(at: tool)
        if isInstalled {
            let script = login.map { "echo cli-\($0)" } ?? "exit 1"
            try "#!/bin/sh\necho >> \"$0.runs\"\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        return GitHubCLI(places: [folder.path])
    }

    private var runs: Int {
        (try? String(contentsOf: folder.appendingPathComponent("gh.runs"), encoding: .utf8))?.count ?? 0
    }

    private func signIn(life: TimeInterval = 28800, token: String? = "token1") -> GitHubSignIn {
        GitHubSignIn(login: "octocat", scopes: ["repo"], token: token, expires: start.addingTimeInterval(life), renewal: "renewal1")
    }

    private func access(
        _ vault: FakeVault, file: GitHubUserFile = userFile(), cli: GitHubCLI, hasSecret: Bool = true, fallsBack: Bool = true
    ) async -> GitHubAccess {
        var app = gitHub.app
        if !hasSecret { app.secret = "" }
        let account = GitHubAccount(
            app: app, vault: vault, file: file, configuration: FakeGitHub.configuration, patience: 20, now: { start },
            pause: { _ in try? await Task.sleep(for: .seconds(3600)) }, open: { _ in false })
        // Given when it is made: nothing may come between that and the first token.
        return GitHubAccess(account: account, cli: cli, fallsBack: fallsBack, now: { start })
    }

    private func row(_ access: GitHubAccess) async -> JSON { await access.status()["account"] ?? .null }

    // MARK: Never signed in, or signed out

    @Test(arguments: [true, false]) func withNoSignInTheGitHubCLIsIsUsedWhateverTheOptionSays(fallsBack: Bool) async throws {
        let access = await access(FakeVault(), file: userFile(nil), cli: try cli("hubot"), fallsBack: fallsBack)
        #expect(await access.token() == "cli-hubot")
        #expect(access.lack == nil)
        let row = await row(access)
        #expect(row["text"]?.text == "Not signed in. Using the GitHub CLI's sign-in, as hubot. To end that too, run gh auth logout.")
        #expect(row["problem"] == false && row["canSignIn"] == true && row["signOut"] == false)
    }

    @Test func withNoSignInAnywhereItSaysWhereToSignIn() async throws {
        let signedOut = await access(FakeVault(), file: userFile(nil), cli: try cli(nil))
        #expect(await signedOut.token() == nil)
        #expect(signedOut.lack == .init(message: "Sign in to GitHub on the Accounts page in Settings. Or sign in to the GitHub CLI:", command: "gh auth login"))

        let missing = await access(FakeVault(), file: userFile(nil), cli: try cli(nil, isInstalled: false))
        #expect(await missing.token() == nil)
        #expect(missing.lack?.command == "brew install gh")
        #expect(await row(missing)["text"]?.text == "Not signed in")
    }

    /// `gh` goes on printing a token that was revoked or has run out. Whoever asked with it is told
    /// what to run, and the account's row does not say that all is well.
    @Test(arguments: [true, false]) func aGitHubCLITokenThatGitHubNoLongerTakesIsSaidWithTheCommand(hasSecret: Bool) async throws {
        let access = await access(FakeVault(), file: userFile(nil), cli: try cli("hubot"), hasSecret: hasSecret)
        #expect(await access.token() == "cli-hubot")
        // Still good: the one who was refused gets it again, as it may have been something else.
        #expect(await access.tokenAfterRefusal() == "cli-hubot")
        #expect(await row(access)["problem"] == false)

        gitHub.answer { $0.path == "/user" ? .init(status: 401, body: #"{"message":"Bad credentials"}"#) : .tokens(2) }
        #expect(await access.tokenAfterRefusal() == nil)
        #expect(access.lack?.command == "gh auth login")
        #expect(
            access.lack?.message
                == (hasSecret
                    ? "GitHub no longer takes the GitHub CLI’s sign-in. Sign in to GitHub on the Accounts page in Settings, or sign in to the GitHub CLI again:"
                    : "GitHub no longer takes the GitHub CLI’s sign-in. Sign in to it again:"))
        // Not given again, and GitHub is not asked about it again.
        let asked = gitHub.requests(to: "/user").count
        #expect(await access.token() == nil)
        #expect(gitHub.requests(to: "/user").count == asked)
        let row = await row(access)
        #expect(row["problem"] == true && row["signOut"] == false)
        #expect(
            row["text"]?.text
                == "\(hasSecret ? "Not signed in" : "This build of TTYrant cannot sign in to GitHub"). GitHub no longer takes the GitHub CLI's sign-in: run gh auth login to sign in to it again.")

        // Signed in to again, `gh` has another token.
        gitHub.answer { _ in FakeGitHub.octocat }
        let again = await self.access(FakeVault(), file: userFile(nil), cli: try cli("octocat"), hasSecret: hasSecret)
        #expect(await again.token() == "cli-octocat")
        #expect(again.lack == nil)
    }

    /// The row finds out for itself, without anybody having been refused first.
    @Test func theRowSaysThatTheGitHubCLIsSignInIsNoLongerGood() async throws {
        gitHub.answer { _ in .init(status: 401, body: #"{"message":"Bad credentials"}"#) }
        let access = await access(FakeVault(), file: userFile(nil), cli: try cli("hubot"))
        let row = await row(access)
        #expect(row["problem"] == true)
        #expect(row["text"]?.text?.contains("Using the GitHub CLI") == false)
        #expect(await access.token() == nil)
        #expect(access.lack?.command == "gh auth login")
    }

    /// A sign-in that could not be read does not fall back on one that GitHub refuses.
    @Test func unreadableWithAGitHubCLIThatGitHubNoLongerTakesSaysSo() async throws {
        gitHub.answer { _ in .init(status: 401, body: #"{"message":"Bad credentials"}"#) }
        let access = await access(unreadable(), cli: try cli("octocat"))
        #expect(await access.token() == nil)
        #expect(
            access.lack?.message
                == "The GitHub sign-in could not be read from the Keychain. GitHub no longer takes the GitHub CLI's sign-in either.")
    }

    // MARK: A sign-in that works

    /// The plugin's own is what is asked with, and `gh` is not run for it.
    @Test func aSignInThatWorksIsUsedAndTheGitHubCLIIsNotRun() async throws {
        let access = await access(FakeVault(signIn()), cli: try cli("hubot"))
        #expect(await access.token() == "token1")
        #expect(access.lack == nil && runs == 0)
    }

    /// For an organization that keeps TTYrant out, the client asks for the other one, and finds out
    /// itself whether it is the same user's.
    @Test func anotherTokenIsOfferedForOrganizationsOnlyWithTheOptionOn() async throws {
        let on = await access(FakeVault(signIn()), cli: try cli("octocat"))
        #expect(await on.fallback() == "cli-octocat")
        let off = await access(FakeVault(signIn()), cli: try cli("octocat"), fallsBack: false)
        let before = runs
        #expect(await off.fallback() == nil)
        #expect(runs == before)
    }

    // MARK: A sign-in that cannot be read

    private func unreadable() -> FakeVault {
        let vault = FakeVault(signIn())
        vault.refuse(reads: true)
        return vault
    }

    @Test func unreadableTheSameUsersGitHubCLIStandsIn() async throws {
        let access = await access(unreadable(), cli: try cli("octocat"))
        #expect(await access.token() == "cli-octocat")
        #expect(access.lack == nil)
        let row = await row(access)
        #expect(row["text"]?.text == "The GitHub sign-in could not be read from the Keychain. Using the GitHub CLI's, as octocat.")
        #expect(row["problem"] == false)
        // Whose the GitHub CLI's token is was asked once for that token.
        _ = await access.token()
        #expect(gitHub.requests(to: "/user").count == 1)
    }

    /// Comments and changes would be made under that name.
    @Test func unreadableAnotherUsersGitHubCLIIsNeverUsed() async throws {
        let access = await access(unreadable(), cli: try cli("hubot"))
        #expect(await access.token() == nil)
        #expect(
            access.lack?.message
                == "The GitHub sign-in could not be read from the Keychain. The GitHub CLI is signed in as hubot, which is another user, so its sign-in is not used.")
        #expect(await row(access)["problem"] == true)
    }

    /// A login can be given up and taken by somebody else: it is the id that counts.
    @Test func theSameLoginWithAnotherIdIsAnotherUser() async throws {
        let access = await access(unreadable(), file: userFile(GitHubUser(login: "octocat", id: 7)), cli: try cli("octocat"))
        #expect(await access.token() == nil)
        #expect(access.lack?.message.contains("another user") == true)
    }

    @Test func unreadableWithTheOptionOffTheGitHubCLIIsNotRun() async throws {
        let access = await access(unreadable(), cli: try cli("octocat"), fallsBack: false)
        #expect(await access.token() == nil)
        #expect(access.lack == .init(message: "The GitHub sign-in could not be read from the Keychain."))
        #expect(runs == 0)
    }

    /// As when the very first read after the update fails: nobody to compare with.
    @Test func unreadableWithNobodyKeptTheGitHubCLIIsNotUsed() async throws {
        let access = await access(unreadable(), file: userFile(nil), cli: try cli("octocat"))
        #expect(await access.token() == nil)
        #expect(access.lack?.message == "The GitHub sign-in could not be read from the Keychain. It is not known whose it was, so the GitHub CLI's is not used.")
        #expect(runs == 0)
    }

    @Test func unreadableWithAGitHubCLIThatIsSignedOutSaysSo() async throws {
        let access = await access(unreadable(), cli: try cli(nil))
        #expect(await access.token() == nil)
        #expect(access.lack?.message == "The GitHub sign-in could not be read from the Keychain. The GitHub CLI is not signed in either.")
    }

    // MARK: Expired or revoked

    /// While `gh` stood in, nothing would say that the sign-in is gone.
    @Test(arguments: [true, false]) func expiredTheGitHubCLIIsNeverUsed(fallsBack: Bool) async throws {
        let file = userFile(GitHubUser(login: "octocat", id: 583231, expired: true))
        let access = await access(FakeVault(), file: file, cli: try cli("octocat"), fallsBack: fallsBack)
        #expect(await access.token() == nil)
        #expect(
            access.lack == .init(message: "The GitHub sign-in as octocat has expired or was revoked. Sign in again on the Accounts page in Settings."))
        #expect(runs == 0)
        let row = await row(access)
        #expect(row["problem"] == true && row["signIn"] == true)
        // Nothing is kept of it, and it can still be ended: the GitHub CLI's is not used before.
        #expect(row["signOut"] == true)
        try await access.account.signOut()
        #expect(await access.token() == "cli-octocat")
        #expect(await self.row(access)["signOut"] == false)
    }

    /// GitHub refuses the renewal: the sign-in is gone for good, and the GitHub CLI does not paper over it.
    @Test func aRenewalThatIsRefusedEndsInExpiredAndNotInTheGitHubCLI() async throws {
        gitHub.answer { $0.path == "/user" ? FakeGitHub.octocat : .json(#"{"error":"bad_refresh_token"}"#) }
        let vault = FakeVault(signIn(life: 60))
        let access = await access(vault, cli: try cli("octocat"))
        #expect(await access.token() == nil)
        #expect(access.lack?.message.contains("has expired or was revoked") == true)
        #expect(runs == 0)
        #expect(await access.token() == nil)
        #expect(runs == 0)
    }

    // MARK: A build without the client secret

    /// It cannot sign anybody in, and says so; the button is of no use and Welcome has nothing to offer.
    @Test func withoutTheClientSecretItCannotSignInAndPointsToTheGitHubCLI() async throws {
        let access = await access(FakeVault(), file: userFile(nil), cli: try cli(nil), hasSecret: false)
        #expect(await access.token() == nil)
        #expect(access.lack == .init(message: "Sign in to the GitHub CLI to use GitHub here:", command: "gh auth login"))
        let row = await row(access)
        #expect(row["canSignIn"] == false)
        #expect(row["text"]?.text == "This build of TTYrant cannot sign in to GitHub")
        await #expect(throws: AccountError.notInThisBuild) { try await access.account.signIn() }
    }

    /// It uses a sign-in another build made for as long as the token lasts, and never asks GitHub to renew it.
    @Test func withoutTheClientSecretASignInIsUsedWhileItLastsAndNeverRenewed() async throws {
        let fresh = await access(FakeVault(signIn()), cli: try cli("hubot"), hasSecret: false)
        #expect(await fresh.token() == "token1")
        // Near its end, where a build that can would renew it: still good, so still used.
        let late = await access(FakeVault(signIn(life: 60)), cli: try cli("hubot"), hasSecret: false)
        #expect(await late.token() == "token1")
        // Run out: as one that cannot be read, the same user's GitHub CLI stands in.
        let old = await access(FakeVault(signIn(life: -60)), cli: try cli("octocat"), hasSecret: false)
        #expect(await old.token() == "cli-octocat")
        #expect(gitHub.requests(to: "/login/oauth/access_token").isEmpty)
        let other = await access(FakeVault(signIn(life: -60)), cli: try cli("hubot"), hasSecret: false)
        #expect(await other.token() == nil)
        #expect(other.lack?.message.hasPrefix("The GitHub sign-in has run out, and this build of TTYrant cannot renew it.") == true)
    }

    // MARK: Organizations that keep TTYrant out

    @Test func anOrganizationThatRefusesIsToldOfForTenMinutesWithItsPage() async throws {
        let clock = OSAllocatedUnfairLock(initialState: start)
        let account = GitHubAccount(
            app: gitHub.app, vault: FakeVault(signIn()), file: userFile(), configuration: FakeGitHub.configuration, patience: 20,
            now: { start }, pause: { _ in try? await Task.sleep(for: .seconds(3600)) }, open: { _ in false })
        let access = GitHubAccess(account: account, cli: try cli(nil), now: { clock.withLock { $0 } })
        await access.note(.init(.approval, organization: "acme"))
        var row = await access.status()["account"] ?? .null
        #expect(row["text"]?.text?.contains("acme has not approved TTYrant") == true)
        #expect(row["link"]?["label"] == "Open GitHub…")
        #expect(row["link"]?["url"]?.text?.hasPrefix("https://") == true)

        clock.withLock { $0 = start.addingTimeInterval(GitHubAccess.memory + 1) }
        row = await access.status()["account"] ?? .null
        #expect(row["text"] == "Signed in as octocat" && row["link"] == nil && row["signOut"] == true)
    }
}
