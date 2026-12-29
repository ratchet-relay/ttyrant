import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost

@Suite(.endsWhenStuck) struct PluginConnectionTests {
    // MARK: Calls

    @Test func startsWithTheFirstCallAndAnswers() async throws {
        let rig = try Rig()
        let params: JSON = ["text": "line\nbreak \"é\" 🎫", "list": [1, true, .null, .number(1.5)]]
        #expect(try await rig.connection.call(method("echo"), params) == params)
        #expect(rig.ended.isEmpty)
    }

    @Test func aSlowCallDoesNotHoldUpTheRest() async throws {
        let rig = try Rig()
        let isAnswered = OSAllocatedUnfairLock(initialState: false)
        let slow = Task {
            _ = try await rig.connection.call(method("wait", timeLimit: 120), ["ms": 60_000])
            isAnswered.withLock { $0 = true }
        }
        for number in 0..<20 { #expect(try await rig.connection.call(method("echo"), .integer(number)) == .integer(number)) }
        #expect(!isAnswered.withLock { $0 })
        slow.cancel()
    }

    @Test func passesOnThePluginsErrors() async throws {
        let rig = try Rig()
        #expect(await failure { try await rig.connection.call(method("refuse")) } == .refused(code: 7, message: "Not today."))
        #expect(
            await failure { try await rig.connection.call(method("unheard")) }
                == .refused(code: PluginMessage.methodNotFoundCode, message: "There is no method test/unheard."))
    }

    @Test func neverAsksForWhatIsNotDeclared() async throws {
        let rig = try Rig()
        #expect(await failure { try await rig.connection.call(method("echo", capability: "other")) } == .notDeclared)
        #expect(
            await failure { try await rig.connection.call(PluginMethod(role: "tickets", name: "search")) } == .notDeclared)
        #expect(try await rig.connection.call(method("echo", capability: "extra"), 1) == 1)
    }

    @Test func doesNotPassOnThePanesEnvironment() async throws {
        setenv("TTYRANT_TEST_LEAK", "1", 1)
        let rig = try Rig()
        let environment = try await rig.connection.call(method("environment"))
        #expect(environment["TTYRANT_TEST_LEAK"] == nil)
        #expect(environment["PATH"]?.text?.contains("/opt/homebrew/bin") == true)
    }

    @Test func keepsWhatThePluginPrints() async throws {
        let rig = try Rig()
        _ = try await rig.connection.call(method("print"))
        #expect(await eventually { rig.logged.contains("trouble") && rig.logged.contains("Ignored: a line of 20 bytes.") })
        #expect(rig.ended.isEmpty)
    }

    /// A line the app cannot use may hold a token: a `secret/keep` that is broken, or not a message at all.
    @Test func theLogNeverShowsWhatAnIgnoredLineHolds() async throws {
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"secret/keep","params":{"field":"token","value":"MARKED-1"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"secret/keep","params":{"field":"MARKED-2","value":"MARKED-3"}}"#,
            #"{"jsonrpc":"2.0","method":"MARKED-4","params":{}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"MARKED-5","params":{"value":"MARKED-6"}}"#,
            #"{"jsonrpc":"2.0","id":77,"result":"MARKED-7"}"#,
            #"{"jsonrpc":"2.0","method":"update","params":{"role":"MARKED-8"}}"#,
            "MARKED-9",
        ]
        let script = """
            read -r line
            printf '%s\\n' '{"jsonrpc":"2.0","id":0,"result":{"api":1,"id":"test-plugin","version":"1"}}'
            cat <<'EOF'
            \(lines.joined(separator: "\n"))
            EOF
            cat > /dev/null
            """
        let rig = try Rig(script: script)
        rig.connection.start()
        #expect(await eventually { rig.logged.contains("Ignored: a line of 8 bytes.") })
        #expect(!rig.logged.contains("MARKED"))
        // What it was is still told, where the app has a name for it.
        #expect(rig.logged.contains("Ignored: update, a line of \(lines[5].utf8.count) bytes."))
        #expect(rig.logged.contains("Ignored: a line of \(lines[0].utf8.count) bytes."))
        #expect(rig.ended.isEmpty)
    }

    // MARK: Canceling

    @Test func aCanceledCallEndsOnBothSides() async throws {
        let rig = try Rig()
        _ = try await rig.pid()
        let task = Task { try await rig.connection.call(method("wait"), ["ms": 60_000]) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        #expect(await failure { try await task.value } == .canceled(.nothingChanged))
        #expect(await eventually { rig.record == ["canceled"] })
        #expect(try await rig.connection.call(method("echo"), 1) == 1)
    }

    @Test func aCallCanceledBeforeItWasSentNeverIs() async throws {
        // Never answers the greeting, so nothing is sent.
        let rig = try Rig(script: "sleep 600")
        let task = Task { try await rig.connection.call(method("change", changes: true)) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        #expect(await failure { try await task.value } == .canceled(.notSent))
    }

    // MARK: Streams

    @Test func aStreamArrivesInPartsAndEnds() async throws {
        let rig = try Rig()
        var numbers: [JSON] = []
        for try await part in try rig.connection.stream(method("stream"), ["count": 50]) { numbers += part }
        #expect(numbers == (0..<50).map { .integer($0) })
    }

    @Test func aStreamMayTakeLongerThanItsLimitButNotBeQuietForLonger() async throws {
        let rig = try Rig()
        var count = 0
        _ = try await rig.pid()
        let steady = method("stream", timeLimit: 2)
        for try await part in try rig.connection.stream(steady, ["count": 10, "ms": 250]) { count += part.count }
        #expect(count == 10)
        let quiet = try rig.connection.stream(method("stream", timeLimit: 0.3), ["count": 2, "ms": 60_000])
        #expect(await failure { for try await _ in quiet {} } == .timedOut(.nothingChanged))
    }

    @Test func lettingGoOfAStreamCancelsIt() async throws {
        let rig = try Rig()
        for try await _ in try rig.connection.stream(method("bigStream")) { break }
        #expect(await eventually { rig.record == ["canceled"] })
        #expect(try await rig.connection.call(method("echo"), 1) == 1)
    }

    @Test func aStreamThatOutrunsItsReaderFailsAlone() async throws {
        let rig = try Rig { $0.unread = 1 << 20 }
        let stream = try rig.connection.stream(method("bigStream"))
        #expect(await eventually { rig.record == ["canceled"] })
        #expect(await failure { for try await _ in stream {} } == .tooFarBehind(.nothingChanged))
        #expect(try await rig.connection.call(method("echo"), 1) == 1)
        #expect(rig.ended.isEmpty)
    }

    // MARK: Hanging

    @Test func aCallThatIsNeverAnsweredFailsAloneWhileOthersAre() async throws {
        // Long enough for the next call to be answered in time on a slow machine, where the test itself
        // may be held up between two calls.
        let rig = try Rig { $0.silence = 5 }
        // Started first: the time limit is for the call.
        _ = try await rig.pid()
        #expect(
            await failure { try await rig.connection.call(method("ignore", timeLimit: 0.3)) } == .timedOut(.nothingChanged))
        // It still answers others, so it is not hung.
        #expect(try await rig.connection.call(method("echo"), 1) == 1)
        #expect(await eventually { rig.logged.contains("never said it stopped") || !rig.ended.isEmpty })
        #expect(rig.ended.isEmpty)
        #expect(try await rig.connection.call(method("echo"), 1) == 1)
    }

    @Test func aPluginThatHangsIsEnded() async throws {
        let rig = try Rig { $0.silence = 0.5 }
        let pid = try await rig.pid()
        let child = pid_t(try #require(try await rig.connection.call(method("child")).integer))
        let frozen = method("freeze", timeLimit: 0.3, changes: true)
        #expect(await failure { try await rig.connection.call(frozen) } == .timedOut(.unknown))
        #expect(await eventually { rig.ended == [.hung] })
        #expect(await eventually { !isRunning(pid) && !isRunning(child) })
        #expect(await failure { try await rig.connection.call(method("echo")) } == .ended(.hung, .notSent))
    }

    @Test func aPluginThatNeverReadsIsEndedAndWhatWaitsIsNotSent() async throws {
        let rig = try Rig {
            // Not over before the calls below have timed out, on a slow machine either.
            $0.silence = 5
            $0.queued = 1 << 20
        }
        _ = try await rig.pid()
        let frozen = Task { await failure { try await rig.connection.call(method("freeze", timeLimit: 0.3)) } }
        #expect(await frozen.value == .timedOut(.nothingChanged))
        // More than the pipe holds, so the next one waits behind it.
        let big = JSON.string(String(repeating: "x", count: 300_000))
        async let partly = failure { try await rig.connection.call(method("echo", timeLimit: 0.3, changes: true), big) }
        try await Task.sleep(for: .milliseconds(50))
        async let waiting = failure { try await rig.connection.call(method("echo", timeLimit: 0.3, changes: true)) }
        #expect(await partly == .timedOut(.unknown))
        #expect(await waiting == .timedOut(.notSent))
        let huge = JSON.string(String(repeating: "x", count: 2 << 20))
        #expect(await failure { try await rig.connection.call(method("echo"), huge) } == .busy)
        #expect(await eventually { rig.ended == [.hung] })
    }

    // MARK: Crashing

    @Test func aCrashFailsWhatWasUnderWay() async throws {
        let rig = try Rig()
        _ = try await rig.pid()
        async let reading = failure { try await rig.connection.call(method("wait"), ["ms": 60_000]) }
        async let changing = failure { try await rig.connection.call(method("wait", changes: true), ["ms": 60_000]) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await failure { try await rig.connection.call(method("crash")) } == .ended(.killed(signal: SIGKILL), .nothingChanged))
        #expect(await reading == .ended(.killed(signal: SIGKILL), .nothingChanged))
        #expect(await changing == .ended(.killed(signal: SIGKILL), .unknown))
        #expect(rig.ended == [.killed(signal: SIGKILL)])
    }

    @Test func aChangeCutShortByACrashIsReceivedOnce() async throws {
        let rig = try Rig()
        #expect(
            await failure { try await rig.connection.call(method("change", changes: true)) }
                == .ended(.killed(signal: SIGKILL), .unknown))
        #expect(rig.record == ["changed"])
    }

    @Test func saysHowItExited() async throws {
        let rig = try Rig()
        #expect(await failure { try await rig.connection.call(method("exit")) } == .ended(.exited(code: 3), .nothingChanged))
    }

    // MARK: Flooding

    @Test(arguments: ["floodLines", "floodEmptyLines", "floodOneLine"])
    func aFloodIsEnded(_ name: String) async throws {
        let rig = try Rig {
            $0.junk = 4 << 20
            $0.line = 4 << 20
        }
        let pid = try await rig.pid()
        #expect(await failure { try await rig.connection.call(method(name)) } == .ended(.flooded, .nothingChanged))
        #expect(await eventually { !isRunning(pid) })
        #expect(rig.ended == [.flooded])
    }

    @Test func aFloodOfErrorsDoesNotHoldUpCalls() async throws {
        let rig = try Rig()
        _ = try await rig.connection.call(method("floodErrors"))
        for _ in 0..<20 { #expect(try await rig.connection.call(method("echo", timeLimit: 5), 1) == 1) }
        #expect(rig.ended.isEmpty)
    }

    // MARK: Starting

    /// Answers the greeting as told, then reads until its input ends.
    private func script(id: String = "test-plugin", api: Int = 1) -> String {
        """
        read -r line
        echo '{"jsonrpc":"2.0","id":0,"result":{"api":\(api),"id":"\(id)","version":"1"}}'
        while read -r line; do
            id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
            echo "{\\"jsonrpc\\":\\"2.0\\",\\"id\\":$id,\\"result\\":\\"from sh\\"}"
        done
        """
    }

    @Test func aScriptCanBeAPlugin() async throws {
        let rig = try Rig(script: script())
        #expect(try await rig.connection.call(method("anything")) == "from sh")
    }

    private func reasonNotToStart(_ rig: Rig) async -> String? {
        guard case .ended(.unfit(let reason), .notSent) = await failure({ try await rig.connection.call(method("echo")) })
        else { return nil }
        return reason
    }

    @Test func refusesAProgramThatIsNotWhatTheManifestSays() async throws {
        #expect(
            await reasonNotToStart(try Rig(script: script(id: "other"))) == "Its program says it is other, not test-plugin.")
        #expect(
            await reasonNotToStart(try Rig(script: script(api: 9)))
                == "Its program is for version 9 of the plugin API, not 1.")
    }

    @Test func saysThatAnInterpreterIsMissing() async throws {
        let rig = try Rig(script: "", manifest: ["interpreter": "no-such-program"])
        #expect(await reasonNotToStart(rig) == "It needs no-such-program, which was not found on this Mac.")
        #expect(!PluginEnding.unfit("").isCrash)
    }

    @Test func aPluginThatNeverAnswersTheGreetingIsEnded() async throws {
        let rig = try Rig(script: "sleep 600") { $0.start = 0.3 }
        #expect(await failure { try await rig.connection.call(method("echo")) } == .ended(.hung, .notSent))
    }

    // MARK: Stopping

    @Test func stoppingClosesItsInputAndEndsWhatItStarted() async throws {
        let rig = try Rig()
        let pid = try await rig.pid()
        let child = pid_t(try #require(try await rig.connection.call(method("child")).integer))
        #expect(isRunning(child))
        rig.connection.stop()
        #expect(await eventually { !isRunning(pid) && !isRunning(child) })
        #expect(rig.ended == [.stopped])
        #expect(await failure { try await rig.connection.call(method("echo")) } == .ended(.stopped, .notSent))
    }

    @Test func whatIsInItsGroupEndsWithItEvenAfterACrash() async throws {
        let rig = try Rig(
            script: """
                read -r line
                echo '{"jsonrpc":"2.0","id":0,"result":{"api":1,"id":"test-plugin","version":"1"}}'
                read -r line
                sleep 600 &
                echo "{\\"jsonrpc\\":\\"2.0\\",\\"id\\":1,\\"result\\":$!}"
                exit 1
                """)
        let answer = try? await rig.connection.call(method("anything")).integer
        let child = pid_t(try #require(answer, "log: \(rig.logged) ended: \(rig.ended)"))
        #expect(await eventually { rig.ended == [.exited(code: 1)] && !isRunning(child) })
    }

    @Test func aPluginThatWillNotStopIsKilled() async throws {
        let rig = try Rig { $0.stop = 0.2 }
        let pid = try await rig.pid()
        async let frozen = failure { try await rig.connection.call(method("freeze")) }
        try await Task.sleep(for: .milliseconds(200))
        rig.connection.stop()
        #expect(await frozen == .ended(.stopped, .nothingChanged))
        #expect(await eventually { !isRunning(pid) })
    }

    @Test func lettingGoOfTheConnectionEndsThePlugin() async throws {
        var rig: Rig? = try Rig()
        let pid = try #require(try await rig?.pid())
        rig = nil
        #expect(await eventually { !isRunning(pid) })
    }
}
