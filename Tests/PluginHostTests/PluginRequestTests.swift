import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost

/// What a plugin asks of the app: to keep a secret, and to open a page.
@Suite(.endsWhenStuck) struct PluginRequestTests {
    private let keep = method("keep")

    // MARK: Keeping a secret

    @Test func aSecretIsKeptAndAnsweredOnlyOnceItIsWritten() async throws {
        let rig = try Rig(manifest: Rig.account)
        rig.holdsAnswers.withLock { $0 = true }
        let isAnswered = OSAllocatedUnfairLock(initialState: false)
        let asking = Task {
            let answer = try await rig.connection.call(keep, ["field": "session", "value": "one"])
            isAnswered.withLock { $0 = true }
            return answer
        }
        #expect(await eventually { rig.keeps.withLock { $0 } == ["session=one"] })
        try await Task.sleep(for: .milliseconds(200))
        #expect(!isAnswered.withLock { $0 })
        rig.holdsAnswers.withLock { $0 = false }
        #expect(try await asking.value == "kept")

        // Without a value it is removed.
        #expect(try await rig.connection.call(keep, ["field": "session"]) == "kept")
        #expect(rig.keeps.withLock { $0 } == ["session=one", "session=nil"])
        #expect(rig.ended.isEmpty)
    }

    @Test func aWriteThatFailedIsAnsweredWithWhy() async throws {
        let rig = try Rig(manifest: Rig.account)
        rig.keepProblem.withLock { $0 = "The Keychain said no." }
        #expect(
            await failure { try await rig.connection.call(keep, ["field": "session", "value": "one"]) }
                == .refused(code: PluginMessage.failedCode, message: "The Keychain said no."))
    }

    /// A secret the user types in is the user's alone to write: a save of the plugin's could cross it.
    @Test func onlyAKeptFieldOfItsOwnAccountIsKept() async throws {
        let typed: [String: JSON] = [
            "settings": [
                "account": [
                    "name": "Test",
                    "fields": [
                        ["id": "site", "type": "text", "label": "Site"],
                        ["id": "token", "type": "secret", "label": "Token", "required": true],
                    ],
                ],
                "fields": [["id": "password", "type": "secret", "label": "Password"]],
            ]
        ]
        let refusal = PluginError.refused(
            code: PluginMessage.invalidParamsCode, message: "That is not a kept field of this plugin's account.")
        let rig = try Rig(manifest: typed)
        for field in ["token", "password", "site", "session", "account", ""] {
            #expect(await failure { try await rig.connection.call(keep, ["field": .string(field), "value": "MARKED"]) } == refusal)
        }
        #expect(rig.keeps.withLock { $0 }.isEmpty)

        // Another plugin's, by the name the Keychain has for it, and the button.
        let kept = try Rig(manifest: Rig.account)
        for field in ["other/session", "github/session", "signIn", "Session"] {
            #expect(await failure { try await kept.connection.call(keep, ["field": .string(field), "value": "MARKED"]) } == refusal)
        }
        #expect(try await kept.connection.call(keep, ["field": "session", "value": "one"]) == "kept")
        #expect(kept.keeps.withLock { $0 } == ["session=one"])
        #expect(kept.logged.contains("not a kept field of its own account"))
        #expect(!kept.logged.contains("MARKED") && !rig.logged.contains("MARKED"))
    }

    @Test func aPluginWithNoSecretFieldHasNoneKept() async throws {
        let rig = try Rig()
        #expect(await failure { try await rig.connection.call(keep, ["field": "session", "value": "one"]) } != nil)
        #expect(rig.keeps.withLock { $0 }.isEmpty)
    }

    @Test func savesAreTakenInTheOrderTheyWereSent() async throws {
        let rig = try Rig(manifest: Rig.account)
        #expect(try await rig.connection.call(method("keepMany"), ["field": "session", "count": 200]) == "kept")
        #expect(rig.keeps.withLock { $0 } == (0...200).map { "session=value-\($0)" })
        // Nobody waited for most of them, and none of it counts against the plugin.
        #expect(rig.ended.isEmpty)
    }

    @Test func whatAStoppedRunAsksToHaveKeptIsKept() async throws {
        let rig = try Rig(manifest: Rig.account)
        try rig.leave("sleep 300\nkeep session renewed\n", as: "last-words")
        let pid = try await rig.pid()
        rig.connection.stop()
        #expect(rig.keeps.withLock { $0 }.isEmpty)
        await rig.connection.gone()
        #expect(!isRunning(pid))
        // Taken before it counts as gone: whoever waited for that has it.
        #expect(rig.keeps.withLock { $0 } == ["session=renewed"])
        #expect(rig.record == ["stopped"])
    }

    /// The main thread waits for the plugins then, and the Keychain is the main actor's.
    @Test func asTheAppQuitsNothingIsKeptAnyMore() async throws {
        let rig = try Rig(manifest: Rig.account)
        try rig.leave("keep session renewed\n", as: "last-words")
        _ = try await rig.pid()
        await withCheckedContinuation { gone in rig.connection.stop(grace: 2) { gone.resume() } }
        #expect(rig.record == ["stopped"])
        #expect(rig.keeps.withLock { $0 }.isEmpty)
    }

    /// One that is ended for what it did is killed at once. What was in the pipe by then is still read.
    @Test func whatARunThatWasEndedHadAskedToHaveKeptIsKept() async throws {
        let rig = try Rig(manifest: Rig.account) { $0.junk = 1 << 12 }
        _ = await failure { try await rig.connection.call(method("floodThenKeep"), ["lines": 100]) }
        await rig.connection.gone()
        #expect(rig.ended == [.flooded])
        #expect(rig.keeps.withLock { $0 } == ["session=late"])
    }

    @Test func oneThatFloodsAfterItsEndIsNotListenedToForLong() async throws {
        let rig = try Rig(manifest: Rig.account) { $0.junk = 1 << 12 }
        // Too much, then too much again, and only then the secret.
        _ = await failure { try await rig.connection.call(method("floodThenKeep"), ["lines": 4000]) }
        await rig.connection.gone()
        #expect(rig.keeps.withLock { $0 }.isEmpty)
    }

    @Test func aProgramThatNeverSaidWhatItIsHasNothingKept() async throws {
        let ask = #"{"jsonrpc":"2.0","id":1,"method":"secret/keep","params":{"field":"session","value":"early"}}"#
        let rig = try Rig(script: "echo '\(ask)'\nread -r line\necho '\(ask)'\ncat > /dev/null", manifest: Rig.account) {
            $0.start = 0.5
        }
        rig.connection.start()
        #expect(await eventually { rig.ended == [.hung] })
        await rig.connection.gone()
        #expect(rig.keeps.withLock { $0 }.isEmpty)
    }

    // MARK: Opening a page

    private func press(_ rig: Rig, _ urls: [String]) async throws -> JSON {
        try await rig.connection.call(PluginSettings.press, ["button": "open", "urls": .array(urls.map(JSON.string))])
    }

    @Test func aPageIsOpenedOnlyWhileAButtonIsHandledAndOnce() async throws {
        let rig = try Rig(manifest: Rig.account)
        #expect(try await rig.connection.call(method("open"), ["url": "https://example.com/"]) == .string("refused \(PluginMessage.notAllowedCode)"))
        #expect(rig.pages.withLock { $0 }.isEmpty)

        #expect(try await press(rig, ["https://example.com/a?b=c", "https://example.com/second"]) == [
            "opened", .string("refused \(PluginMessage.notAllowedCode)"),
        ])
        #expect(rig.pages.withLock { $0 }.map(\.absoluteString) == ["https://example.com/a?b=c"])

        // Not after the button was handled either, and each press has its own.
        #expect(try await rig.connection.call(method("open"), ["url": "https://example.com/"]) == .string("refused \(PluginMessage.notAllowedCode)"))
        #expect(try await press(rig, ["https://example.com/again"]) == ["opened"])
        #expect(rig.pages.withLock { $0 }.count == 2)
        #expect(rig.ended.isEmpty)
    }

    @Test func anAddressThatIsRefusedDoesNotUseUpThePress() async throws {
        let rig = try Rig(manifest: Rig.account)
        #expect(try await press(rig, ["https://evil.example/", "https://example.com/"]) == [
            .string("refused \(PluginMessage.invalidParamsCode)"), "opened",
        ])
        #expect(rig.pages.withLock { $0 }.map(\.absoluteString) == ["https://example.com/"])
        // The log says that it asked, not for what.
        #expect(rig.logged.contains("a page that its manifest does not allow"))
        #expect(!rig.logged.contains("evil"))
    }

    @Test func aPluginThatListsNoPagesHasNoneOpened() async throws {
        var manifest = Rig.account
        manifest["pages"] = nil
        let rig = try Rig(manifest: manifest)
        #expect(try await press(rig, ["https://example.com/"]) == [.string("refused \(PluginMessage.invalidParamsCode)")])
        #expect(rig.pages.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [
        "http://example.com/", "HTTP://example.com/", "ftp://example.com/", "file:///etc/passwd", "example.com", "//example.com/",
        "javascript:alert(1)", "https:example.com", "https:///example.com",
        "https://user@example.com/", "https://user:word@example.com/", "https://:word@example.com/", "https://@example.com/",
        "https://example.com:8443/", "https://example.com:80/", "https://example.com:/",
        "https://sub.example.com/", "https://example.com.evil.test/", "https://evilexample.com/", "https://example.co/",
        "https://example.com@evil.test/", "https://evil.test/example.com", "https://evil.test#@example.com/",
        "https://evil.test\\@example.com/", "https://example.com\\@evil.test/", "https://example.com\\.evil.test/",
        "https://example.com%2eevil.test/", "https://exa mple.com/", " https://example.com/", "https://example.com/\n",
        "https://example.com/\u{0}", "https://ex\u{0430}mple.com/", "https://example.com/caf\u{e9}", "https://[::1]/", "https://127.0.0.1/",
        "https://example.com./", "",
    ])
    func anAddressThatBreaksARuleIsNotOpened(_ address: String) {
        #expect(PluginPages(hosts: ["example.com"]).address(address) == nil)
    }

    @Test(arguments: [
        ("https://example.com", "https://example.com"), ("https://example.com/", "https://example.com/"),
        ("HTTPS://EXAMPLE.com/Login?state=a%20b&x=1#top", "HTTPS://EXAMPLE.com/Login?state=a%20b&x=1#top"),
        ("https://example.com:443/a", "https://example.com:443/a"), ("https://other.test/a/b", "https://other.test/a/b"),
    ])
    func anAddressThatKeepsTheRulesIsOpenedAsItWasParsed(_ address: String, _ opened: String) throws {
        let url = try #require(PluginPages(hosts: ["example.com", "other.test"]).address(address))
        #expect(url.absoluteString == opened)
        #expect(["example.com", "other.test"].contains(url.host()?.lowercased()))
    }

    @Test func anAddressThatIsFarTooLongIsNotOpened() {
        let pages = PluginPages(hosts: ["example.com"])
        #expect(pages.address("https://example.com/" + String(repeating: "a", count: 4000)) != nil)
        #expect(pages.address("https://example.com/" + String(repeating: "a", count: 5000)) == nil)
    }

    // MARK: Secrets that could not be read

    @Test func aSecretThatCouldNotBeReadIsNamedInTheGreetingAndWithTheSettings() async throws {
        let rig = try Rig(manifest: Rig.account, settings: PluginSettingValues(["site": "a"], unreadable: ["session"]))
        #expect(try await rig.connection.call(method("unreadable")) == ["session"])
        #expect(try await rig.connection.call(method("settings")) == ["site": "a"])

        rig.connection.update(PluginSettingValues(["site": "a", "session": "read"]))
        #expect(try await rig.connection.call(method("unreadable")) == [])
        #expect(try await rig.connection.call(method("settings")) == ["site": "a", "session": "read"])

        rig.connection.update(PluginSettingValues(["site": "a"], unreadable: ["session"]))
        #expect(try await rig.connection.call(method("unreadable")) == ["session"])
    }

    /// The app tells a plugin nothing of its own save, so the plugin's side has to know what that means.
    @Test func aFieldThePluginHasHadKeptIsNoLongerOneThatCouldNotBeRead() async throws {
        let rig = try Rig(manifest: Rig.account, settings: PluginSettingValues(unreadable: ["session"]))
        #expect(try await rig.connection.call(method("unreadable")) == ["session"])
        rig.keepProblem.withLock { $0 = "No." }
        _ = await failure { try await rig.connection.call(keep, ["field": "session", "value": "one"]) }
        #expect(try await rig.connection.call(method("unreadable")) == ["session"])
        rig.keepProblem.withLock { $0 = nil }
        #expect(try await rig.connection.call(keep, ["field": "session", "value": "one"]) == "kept")
        #expect(try await rig.connection.call(method("unreadable")) == [])
    }
}
