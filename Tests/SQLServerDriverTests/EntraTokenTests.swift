import Foundation
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

/// A script stands in for `az`: nothing here signs in to anything.
@Suite struct EntraTokenTests {
    /// Runs `body` with a folder that has an `az` of these lines.
    private func withAz(_ lines: String, _ body: (EntraToken, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("az-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let az = folder.appendingPathComponent("az")
        try "#!/bin/sh\n\(lines)\n".write(to: az, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: az.path)
        try await body(EntraToken(places: ["/nonexistent", folder.path, "/usr/bin", "/bin"], patience: 20), folder)
    }

    private func failure(_ token: EntraToken, tenant: String? = nil) async -> DatabaseError? {
        do {
            _ = try await token.ask(tenant: tenant)
            return nil
        } catch { return error as? DatabaseError }
    }

    @Test func theTokenIsAskedForAzureSQL() async throws {
        try await withAz(#"printf '%s\n' "$@" >"$(dirname "$0")/asked"; echo '{"accessToken": "a.b-c_d", "tenant": "t"}'"#) { token, folder in
            #expect(try await token.ask(tenant: nil) == "a.b-c_d")
            func asked() throws -> [String] {
                try String(contentsOf: folder.appendingPathComponent("asked"), encoding: .utf8).split(separator: "\n").map(String.init)
            }
            #expect(try asked().starts(with: ["account", "get-access-token", "--resource", "https://database.windows.net/"]))
            #expect(try !asked().contains { $0.hasPrefix("--tenant") })
            _ = try await token.ask(tenant: "--debug")
            #expect(try asked().last == "--tenant=--debug")
        }
    }

    @Test func theFormSaysWhenThereIsNoAz() async throws {
        #expect(EntraToken(places: ["/nonexistent"]).note
            == "Needs Azure's az command, which was not found. [How to install it](https://learn.microsoft.com/cli/azure/install-azure-cli-macos)")
        try await withAz("exit 1") { token, _ in #expect(token.note.contains("not found") == false) }
    }

    @Test func whatIsMissingIsSaid() async throws {
        let none = await failure(EntraToken(places: ["/nonexistent"]))
        #expect(none?.message.contains("was not found") == true && none?.hint?.contains("brew install azure-cli") == true)
        #expect(none?.hint?.contains("“az login --allow-no-subscriptions”") == true)
        // As az 2.94.1 says it.
        try await withAz("echo \"ERROR: Please run 'az login' to setup account.\" >&2; exit 1") { token, _ in
            let error = await failure(token, tenant: "example.test")
            #expect(error?.message.contains("not signed in") == true && error?.hint?.contains("“az login --tenant example.test --allow-no-subscriptions”") == true)
        }
        // As its `aad_error_handler` puts it, for one that has to prove itself again.
        try await withAz("""
            cat >&2 <<'END'
            ERROR: AADSTS50076: You must use multi-factor authentication.
            Run the command below to authenticate interactively; additional arguments may be added as needed:
            az logout
            az login --tenant "t" --scope "https://database.windows.net//.default"
            END
            exit 1
            """) { token, _ in
            let error = await failure(token)
            #expect(error?.hint == #"Run “az login --tenant "t" --scope "https://database.windows.net//.default" --allow-no-subscriptions” in a terminal, then connect again."#)
            #expect(error?.message.contains("not signed in") == false && error?.detail?.contains("AADSTS50076") == true)
        }
        try await withAz("printf 'ERROR: no such tenant\\nTraceback (most recent call last):\\n  File x\\n' >&2; exit 1") { token, _ in
            #expect(await failure(token)?.detail == "ERROR: no such tenant")
        }
        try await withAz("echo 'ERROR: no network' >&2; exit 1") { token, _ in
            #expect(await failure(token)?.detail == "ERROR: no network")
        }
    }

    /// Even an answer that makes no sense may have the token in it.
    @Test func noErrorHasTheAnswer() async throws {
        for answer in ["secret-token", #"{"accessToken": "secret token"}"#, #"{"token": "secret-token"}"#] {
            try await withAz("echo '\(answer)'") { token, _ in
                let error = try #require(await failure(token))
                #expect(!"\(error) \(error.detail ?? "") \(error.hint ?? "")".contains("secret"))
            }
        }
    }

    @Test func aLongAnswerIsReadWhole() async throws {
        try await withAz(#"printf '{"accessToken": "'; head -c 300000 /dev/zero | tr '\0' x; printf '"}'"#) { token, _ in
            let answer = try await token.ask(tenant: nil)
            #expect(answer.count == 300_000)
        }
    }

    @Test func itIsNotWaitedForForever() async throws {
        try await withAz("exec sleep 120") { token, _ in
            var hasty = token
            hasty.patience = 0.5
            var patient = token
            patient.patience = 120
            let start = ContinuousClock.now
            #expect(await failure(hasty)?.message.contains("did not answer") == true)
            let asking = Task { [patient] in try await patient.ask(tenant: nil) }
            try await Task.sleep(for: .milliseconds(300))
            asking.cancel()
            await #expect(throws: CancellationError.self) { try await asking.value }
            // Long, for a machine that is busy.
            #expect(ContinuousClock.now - start < .seconds(60))
        }
    }
}
