import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost

/// How the app's accounts reach a plugin that asks for them.
@Suite(.endsWhenStuck) struct PluginAccountTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-host-\(UUID().uuidString)")

    private static func account(_ token: String) -> [String: JSON] { ["github": ["token": .string(token)]] }

    private func makeSupervisor(
        asksFor names: JSON = ["github"], accounts: @escaping PluginConnection.Accounts
    ) throws -> PluginSupervisor {
        PluginSupervisor(
            try Rig.makePlugin(in: root, manifest: ["accounts": names]), isOn: true, folders: PluginFolders(root: root),
            appVersion: "0.0.0", accounts: accounts)
    }

    @Test func theTokenIsTheLatestOneAtEachCall() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let latest = OSAllocatedUnfairLock(initialState: Self.account("one"))
        let supervisor = try makeSupervisor { latest.withLock { $0 } }
        defer { supervisor.turn(on: false) }
        let pid = try await supervisor.call(method("pid"))
        #expect(try await supervisor.call(method("token")) == "one")

        latest.withLock { $0 = Self.account("two") }
        #expect(try await supervisor.call(method("token")) == "two")
        latest.withLock { $0 = [:] }
        #expect(try await supervisor.call(method("token")) == .null)
        #expect(try await supervisor.call(method("pid")) == pid)
    }

    @Test func aCallUnderWayHearsOfANewOne() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let latest = OSAllocatedUnfairLock(initialState: Self.account("one"))
        let supervisor = try makeSupervisor { latest.withLock { $0 } }
        defer { supervisor.turn(on: false) }
        let stream = try await supervisor.stream(method("tokens"))
        var tokens = stream.makeAsyncIterator()
        #expect(try await tokens.next() == ["one"])
        latest.withLock { $0 = Self.account("two") }
        await supervisor.updateAccounts()
        #expect(try await tokens.next() == ["two"])
    }

    /// A token may have run out since it was given. It is told also when nothing has changed.
    @Test func aPluginCanAskForItsAccountsAnew() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let latest = OSAllocatedUnfairLock(initialState: Self.account("one"))
        let supervisor = try makeSupervisor { latest.withLock { $0 } }
        defer { supervisor.turn(on: false) }
        #expect(try await supervisor.call(method("token")) == "one")
        let began = Date()
        #expect(try await supervisor.call(method("renewed")) == "one")
        // It was answered, and did not give up on waiting.
        #expect(Date().timeIntervalSince(began) < 9)
    }

    /// Such as one read just before the user signed out.
    @Test func anOlderAnswerThatComesLateIsNotTaken() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let asks = OSAllocatedUnfairLock(initialState: 0)
        let isLetThrough = OSAllocatedUnfairLock(initialState: false)
        let supervisor = try makeSupervisor {
            let ask = asks.withLock { asks in
                asks += 1
                return asks
            }
            guard ask == 2 else { return ask < 2 ? Self.account("first") : [:] }
            while !isLetThrough.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            return Self.account("late")
        }
        defer { supervisor.turn(on: false) }
        // Its second ask is let through only later.
        #expect(try await supervisor.call(method("pid")) != .null)
        let stream = Task { await supervisor.updateAccounts() }
        #expect(await eventually { asks.withLock { $0 } == 2 })
        let open = Task { try await supervisor.stream(method("tokens")) }
        var tokens = try await open.value.makeAsyncIterator()
        #expect(try await tokens.next() == [.null])
        isLetThrough.withLock { $0 = true }
        await stream.value
        // Whatever it was told, it was told before this gets there.
        let silence = Task { try await tokens.next() }
        try await Task.sleep(for: .milliseconds(300))
        silence.cancel()
        #expect(await failure { try await silence.value } != nil)
    }

    @Test func onlyOneThatAsksForItCausesItToBeRead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let asks = OSAllocatedUnfairLock(initialState: 0)
        let supervisor = try makeSupervisor(asksFor: []) {
            asks.withLock { $0 += 1 }
            return Self.account("one")
        }
        defer { supervisor.turn(on: false) }
        #expect(try await supervisor.call(method("token")) == .null)
        #expect(try await supervisor.call(method("token")) == .null)
        #expect(asks.withLock { $0 } == 0)
    }

    /// Only of an account it asks for.
    @Test func aRefusalReachesTheApp() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for (names, count) in [(["github"], 1), ([], 0)] as [(JSON, Int)] {
            let told = OSAllocatedUnfairLock(initialState: [JSON]())
            let supervisor = PluginSupervisor(
                try Rig.makePlugin(in: root, manifest: ["accounts": names]), isOn: true, folders: PluginFolders(root: root),
                appVersion: "0.0.0", onRefused: { _, refusal in told.withLock { $0.append(refusal) } })
            defer { supervisor.turn(on: false) }
            // Sent before the answer, so it was heard by then.
            _ = try await supervisor.call(method("refused"), ["account": "other", "refusal": "no"])
            _ = try await supervisor.call(method("refused"), ["account": "github", "refusal": "acme"])
            #expect(told.withLock { $0 } == Array(repeating: "acme", count: count))
        }
    }

    @Test func theManifestNamesAccountsThereAre() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try Rig.makePlugin(in: root, script: "", manifest: ["accounts": ["github"]]).manifest.accounts == [.gitHub])
        #expect(try Rig.makePlugin(in: root, script: "").manifest.accounts.isEmpty)
        #expect(throws: PluginManifest.Problem("It needs an account this version of TTYrant does not have: other.")) {
            try Rig.makePlugin(in: root, script: "", manifest: ["accounts": ["other"]])
        }
    }
}
