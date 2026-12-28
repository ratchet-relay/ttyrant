import Foundation
import PluginKit
import Testing
import os

@testable import github

/// No token, no renewal token, no code from the browser and no client secret gets anywhere but GitHub
/// and the Keychain. A sign-in, a renewal, a save that fails and a renewal GitHub refuses are run with
/// marked values, and everything else that comes of them is searched for the marks: the errors, as
/// they are thrown and as the app is sent them, the account's row and what the panels say, what is
/// counted as usage, and the files in the plugin's data folder.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct GitHubSecretsTests {
    private static let marks = ["MARKsecret", "MARKcode", "MARKtokenA", "MARKrenewalA", "MARKtokenB", "MARKrenewalB"]

    private final class Seen: Sendable {
        let texts = OSAllocatedUnfairLock(initialState: [String]())

        func note(_ what: String, _ text: String) { texts.withLock { $0.append("\(what): \(text)") } }

        /// As the plugin's server sends any error to the app, and as it is shown.
        func note(_ what: String, error: any Error) {
            note(what, "\(error)")
            note(what, String(reflecting: error))
            note(what, error.localizedDescription)
        }
    }

    private static func visit(_ page: URL, code: String) async throws {
        let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        var address = try #require(URLComponents(string: item("redirect_uri")))
        address.percentEncodedQuery = "code=\(code)&state=\(item("state"))"
        _ = try await URLSession(configuration: .ephemeral).data(from: try #require(address.url))
    }

    @Test func nothingSecretLeavesForAnywhereButGitHubAndTheKeychain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-secrets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            GitHubAccess.lack.withLock { $0 = nil }
        }
        let seen = Seen()
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        @Sendable func tokens(_ letter: String) -> FakeGitHub.Reply {
            .json(#"{"access_token":"MARKtoken\#(letter)","scope":"repo","expires_in":28800,"refresh_token":"MARKrenewal\#(letter)"}"#)
        }
        let gitHub = FakeGitHub { $0.path == "/user" ? FakeGitHub.octocat : tokens("A") }
        var app = gitHub.app
        app.secret = "MARKsecret"
        let vault = FakeVault()
        let account = GitHubAccount(
            app: app, vault: vault, file: GitHubUserFile(folder: folder.path), configuration: FakeGitHub.configuration, patience: 20,
            now: { clock.withLock { $0 } }, pause: { _ in try? await Task.sleep(for: .seconds(3600)) },
            count: { purpose, isOther in seen.note("usage", "\(purpose.rawValue) \(isOther)") },
            open: { page in
                seen.note("page", page.absoluteString)
                _ = Task { try await Self.visit(page, code: "MARKcode") }
                return true
            })
        // No GitHub CLI: nothing of this Mac's is run.
        let access = GitHubAccess(account: account, cli: GitHubCLI(places: [folder.path]), now: { clock.withLock { $0 } })
        func look(_ what: String) async {
            seen.note(what, "\(await access.status())")
            seen.note(what, "\(GitHubAccess.lack.withLock { $0 }.map { "\($0)" } ?? "")")
            seen.note(what, "\((try? await account.known()).map { "\($0)" } ?? "")")
        }

        // A sign-in. GitHub was sent what it needs.
        #expect(try await account.signIn() == .signedIn(login: "octocat"))
        #expect(await access.token() == "MARKtokenA")
        let asked = try #require(gitHub.requests(to: "/login/oauth/access_token").first)
        #expect(asked.body.contains("MARKsecret") && asked.body.contains("MARKcode"))
        await look("signed in")

        // A renewal whose save fails.
        gitHub.answer { $0.path == "/user" ? FakeGitHub.octocat : tokens("B") }
        vault.refuse(writes: true)
        clock.withLock { $0 += 28800 - 60 }
        #expect(await access.token() == "MARKtokenB")
        #expect(await account.isUnsaved)
        await look("unsaved")
        do { try await account.signOut() } catch { seen.note("sign-out", error: error) }
        vault.refuse()

        // GitHub's own words for a sign-in it will not have, and a browser's refusal.
        gitHub.answer { _ in
            .json(#"{"error":"incorrect_client_credentials","error_description":"The client_id and/or client_secret passed are incorrect."}"#)
        }
        do { _ = try await account.signIn() } catch { seen.note("sign-in", error: error) }
        await look("refused sign-in")

        // A renewal GitHub refuses, and one it cannot be reached for.
        gitHub.answer { $0.path == "/user" ? FakeGitHub.octocat : tokens("A") }
        #expect(try await account.signIn() == .signedIn(login: "octocat"))
        clock.withLock { $0 += 28800 - 60 }
        gitHub.answer { _ in .offline }
        do { _ = try await account.token() } catch { seen.note("offline", error: error) }
        await look("offline")
        gitHub.answer { _ in .json(#"{"error":"bad_refresh_token","error_description":"The refresh token passed is incorrect or expired."}"#) }
        do { _ = try await account.token() } catch { seen.note("refused renewal", error: error) }
        #expect(await access.token() == nil)
        await look("expired")
        await access.finish()

        // The plugin's data folder: who is signed in is there, and that is no secret.
        for name in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let file = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file) else { continue }
            seen.note("file \(name)", String(decoding: data, as: UTF8.self))
        }

        let texts = seen.texts.withLock { $0 }
        #expect(texts.contains { $0.hasPrefix("usage: Renewing the sign-in") } && texts.contains { $0.hasPrefix("file signed-in.json") })
        #expect(texts.contains { $0.hasPrefix("refused renewal") } && texts.contains { $0.hasPrefix("sign-in:") })
        for mark in Self.marks {
            // Not the text itself in the failure: it may hold the others.
            let places = texts.filter { $0.contains(mark) }.map { String($0.prefix { $0 != ":" }) }
            #expect(places.isEmpty, "\(mark) got out")
        }
    }
}
