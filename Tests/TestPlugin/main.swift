import Foundation
import PluginKit

// A plugin for the tests of the plugin host: well behaved until a call asks
// it not to be. Never part of the app.

/// Writes to the standard output past the server, for as long as it takes.
func flood(_ descriptor: Int32, with text: String) -> Never {
    let bytes = Array(String(repeating: text, count: 1 << 12).utf8)
    while write(descriptor, bytes, bytes.count) > 0 {}
    exit(1)
}

/// Signals the plugin itself and never returns: other threads run on for a
/// moment after the signal, and this one could still answer the call.
func strike(_ number: Int32) -> Never {
    kill(getpid(), number)
    while true { sleep(1) }
}

/// Adds a line to a file in the plugin's data folder, which the tests read.
func record(_ line: String, in call: PluginServer.Call) { record(line, in: call.app) }

func record(_ line: String, in app: PluginServer.App) {
    let path = app.dataFolder + "/record"
    let file = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard file >= 0 else { return }
    defer { close(file) }
    let bytes = Array((line + "\n").utf8)
    _ = write(file, bytes, bytes.count)
}

func milliseconds(_ params: JSON) -> Duration { .milliseconds(params["ms"]?.integer ?? 0) }

/// A file the tests put in the plugin's data folder to have it behave some way; nil without one.
func note(_ name: String, in app: PluginServer.App) -> String? {
    try? String(contentsOfFile: app.dataFolder + "/" + name, encoding: .utf8)
}

/// What the app answered to a page the plugin asked to have opened, in a word.
func open(_ url: String, in app: PluginServer.App) async -> String {
    do { return try await app.open(page: url) ? "opened" : "not opened" } catch let refusal as PluginServer.Refusal {
        return "refused \(refusal.code)"
    } catch {
        return "failed"
    }
}

PluginServer(
    id: "test-plugin", version: "1.0.0",
    handlers: [
        "test/echo": { params, _ in params },
        "test/settings": { _, call in call.settings },
        "test/token": { _, call in call.token(for: "github").map(JSON.string) ?? .null },
        "test/renewed": { _, call in
            await call.app.renewAccounts()
            return call.token(for: "github").map(JSON.string) ?? .null
        },
        "test/refused": { params, call in
            call.refused(params["account"]?.text ?? "", params["refusal"] ?? .null)
            return .null
        },
        "test/update": { params, call in
            call.app.send(PluginUpdate(role: params["role"]?.text ?? "", cause: "e1", content: params["content"] ?? .null))
            return .null
        },
        // Its token, and again each time it is another one.
        "test/tokens": { _, call in
            var last: JSON?
            while true {
                let token = call.token(for: "github").map(JSON.string) ?? .null
                if token != last { call.send([token]) }
                last = token
                try await Task.sleep(for: .milliseconds(5))
            }
        },
        "settings/status": { _, call in
            // What a test wants answered, or how the account stands.
            if let wanted = note("status", in: call.app), let answer = try? JSONDecoder().decode(JSON.self, from: Data(wanted.utf8)) {
                return answer
            }
            if !call.app.unreadable.isEmpty { return ["account": ["text": "Unreadable, using another", "problem": true]] }
            // Once it runs it goes by what it has, not by what the app last told it.
            if let session = note("session", in: call.app) ?? call.settings["session"]?.text, !session.isEmpty {
                return ["account": ["text": .string("Session \(session)")]]
            }
            return ["account": ["text": .string("Signed in to \(call.settings["site"]?.text ?? "nothing")")]]
        },
        "settings/press": { params, call in
            switch params["button"]?.text {
            // Asks for each of the pages, and says what came of it.
            case "open":
                guard case .array(let urls) = params["urls"] else { return [] }
                var answers: [JSON] = []
                for url in urls { answers.append(.string(await open(url.text ?? "", in: call.app))) }
                return .array(answers)
            // As a sign-in in the browser goes: a page, and then a secret to keep.
            case "signIn":
                record(await open("https://example.com/login?state=1", in: call.app), in: call)
                let token = note("token", in: call.app) ?? "token-1"
                try await call.app.keep(token, for: "session")
                try? token.write(toFile: call.app.dataFolder + "/session", atomically: true, encoding: .utf8)
                record("signed in", in: call)
                return .null
            default:
                do { try await Task.sleep(for: .seconds(600)) } catch {
                    record("press canceled", in: call)
                    throw error
                }
                return .null
            }
        },
        "settings/signOut": { _, call in
            if note("stubborn", in: call.app) != nil { throw PluginServer.Refusal("Not signing out.") }
            try? "".write(toFile: call.app.dataFolder + "/session", atomically: true, encoding: .utf8)
            try await call.app.keep(nil, for: "session")
            record("signed out", in: call)
            return .null
        },
        "test/keep": { params, call in
            try await call.app.keep(params["value"]?.text, for: params["field"]?.text ?? "")
            return "kept"
        },
        // Many saves of one field without waiting, and then one that is waited for.
        "test/keepMany": { params, call in
            let field = params["field"]?.text ?? ""
            let count = params["count"]?.integer ?? 0
            for number in 0..<count { call.app.keepUnanswered("value-\(number)", for: field) }
            try await call.app.keep("value-\(count)", for: field)
            return "kept"
        },
        "test/open": { params, call in .string(await open(params["url"]?.text ?? "", in: call.app)) },
        "test/unreadable": { _, call in .array(call.app.unreadable.sorted().map(JSON.string)) },
        // Far too much that nobody asked for and, behind it in the same write, a secret to keep.
        "test/floodThenKeep": { params, _ in
            let junk = String(repeating: "not a message\n", count: params["lines"]?.integer ?? 0)
            let keep = #"{"jsonrpc":"2.0","id":900,"method":"secret/keep","params":{"field":"session","value":"late"}}"#
            let bytes = Array((junk + keep + "\n").utf8)
            var written = 0
            while written < bytes.count {
                let count = bytes[written...].withUnsafeBytes { write(1, $0.baseAddress, $0.count) }
                guard count > 0 else { break }
                written += count
            }
            while true { sleep(1) }
        },
        "test/pid": { _, _ in .integer(Int(getpid())) },
        "test/environment": { _, _ in .object(ProcessInfo.processInfo.environment.mapValues(JSON.string)) },
        "test/refuse": { _, _ in throw PluginServer.Refusal(code: 7, "Not today.") },
        // Ends early when canceled, and says so in the record.
        "test/wait": { params, call in
            do {
                try await Task.sleep(for: milliseconds(params))
            } catch {
                record("canceled", in: call)
                throw error
            }
            return "done"
        },
        // Neither answers nor hears of being canceled.
        "test/ignore": { _, _ in
            while true { try? await Task.detached { try await Task.sleep(for: .seconds(1)) }.value }
        },
        "test/change": { _, call in
            record("changed", in: call)
            strike(SIGKILL)
        },
        // Stops dead: it answers nothing and reads nothing.
        "test/freeze": { _, _ in strike(SIGSTOP) },
        "test/crash": { _, _ in strike(SIGKILL) },
        "test/exit": { _, _ in exit(3) },
        "test/stream": { params, call in
            for number in 0..<(params["count"]?.integer ?? 0) {
                call.send([.integer(number)])
                try await Task.sleep(for: milliseconds(params))
            }
            return .null
        },
        "test/bigStream": { _, call in
            let item = JSON.string(String(repeating: "x", count: 1 << 16))
            while !Task.isCancelled { call.send([item]) }
            record("canceled", in: call)
            throw CancellationError()
        },
        "test/floodLines": { _, _ in flood(1, with: "not a message\n") },
        "test/floodEmptyLines": { _, _ in flood(1, with: "\n") },
        "test/floodOneLine": { _, _ in flood(1, with: "x") },
        "test/floodErrors": { _, _ in
            Thread.detachNewThread { flood(2, with: "error\n") }
            return .null
        },
        "test/print": { _, _ in
            print("a library says hello")
            fflush(stdout)
            FileHandle.standardError.write(Data("trouble\n".utf8))
            return .null
        },
        // Starts a program that would outlive the plugin and keep its pipes open.
        "test/child": { _, _ in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["600"]
            try child.run()
            return .integer(Int(child.processIdentifier))
        },
    ],
    onEvent: { event, app in
        // Out of order, if they were not taken one at a time.
        if event.name == .sessionStarted { try? await Task.sleep(for: .milliseconds(50)) }
        record("event \(event.name.rawValue) \(event.command ?? "")", in: app)
        if event.name == .systemWoke { strike(SIGKILL) }
    },
    onContext: { context, app in
        record("context \(context.isInFront) \(context.agents.map(\.id).joined(separator: ","))", in: app)
        if let shown = context.shownTickets {
            let agents = context.agents.map { "\($0.id):\(($0.tickets ?? []).joined()):\($0.session ?? "-"):\($0.folders.count)" }
            record("tickets \(agents.joined()) \(shown.joined()) \((context.openTickets ?? []).joined())", in: app)
        }
        for agent in context.agents where agent.pulls != nil {
            record("pulls \(agent.id) \((agent.pulls ?? []).joined()) \((agent.awaitedPulls ?? []).joined())", in: app)
        }
    },
    // What a test wants done as the plugin is stopped, a line each: `keep <field> <value>` and `sleep <ms>`.
    onStop: { app in
        for line in (note("last-words", in: app) ?? "").split(separator: "\n") {
            let words = line.split(separator: " ").map(String.init)
            if words.first == "keep", words.count == 3 { app.keepUnanswered(words[2], for: words[1]) }
            if words.first == "sleep", words.count == 2 { try? await Task.sleep(for: .milliseconds(Int(words[1]) ?? 0)) }
        }
        if note("last-words", in: app) != nil { record("stopped", in: app) }
    }
).run()
