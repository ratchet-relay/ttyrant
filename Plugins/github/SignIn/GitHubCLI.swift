import Foundation
import LocalGit
import os

/// GitHub's `gh` tool, whose sign-in stands in for the plugin's own where
/// `GitHubAccess` lets it.
struct GitHubCLI: Sendable {
    /// What signs it in, for the user to run in a terminal.
    static let signInCommand = "gh auth login"

    /// The folders `gh` is looked for in, in order.
    let places: [String]
    /// How long a `gh` is waited for, in seconds. It is never ended for
    /// taking longer: it may be renewing the user's sign-in, which is lost
    /// when that is cut short.
    private let patience: Double
    /// Shared by all copies.
    private let runs = Runs()

    init(places: [String], patience: Double = 10) {
        self.places = places
        self.patience = patience
    }

    /// Where the app has the plugin look, which includes Homebrew's folders: an app started from
    /// the Dock has no `PATH` of the user's.
    static let standard = GitHubCLI(
        places: (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init))

    /// Where `gh` is. Looked up each time: it may be installed while the plugin runs.
    var tool: String? {
        places.map { $0 + "/gh" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The token `gh` is signed in to github.com with, without asking GitHub
    /// whether it is still good. All who ask while a `gh` is at it get the
    /// answer of that one. Blocking, for ten seconds at most, and not at all
    /// while one that has had its ten seconds is still running.
    func token() -> String? {
        let run = runs.shared { [self] ended in start(["auth", "token", "--hostname", "github.com"], ended: ended) }
        guard let ran = run?.wait(), ran.status == 0 else { return nil }
        let token = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Waits for a `gh` that is running, however long it takes: the plugin is
    /// stopping, and a `gh` that is killed with it while it renews its token
    /// can lose the user's sign-in. Blocking.
    func finish() {
        runs.running?.waitForEnd()
    }

    /// Starts `gh`. `ended` is called once it has ended, before those who
    /// wait for it go on; never when it could not be started.
    private func start(_ arguments: [String], ended: @escaping @Sendable () -> Void) -> Run? {
        guard let tool else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Nobody is there to answer a question.
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["NO_COLOR"] = "1"
        // `gh` runs git, which must be found too.
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        guard (try? process.run()) != nil else { return nil }
        let run = Run(patience: patience)
        // Read to the end also when nobody waits any more: a full pipe would
        // hold `gh` up. On a thread of its own, as that may take forever.
        Thread.detachNewThread {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            exit.wait()
            ended()
            run.end(process.terminationStatus, data)
        }
        return run
    }

    /// A `gh` that was started.
    private final class Run: Sendable {
        private let deadline: DispatchTime
        private let running = DispatchGroup()
        private let result = OSAllocatedUnfairLock<(status: Int32, output: Data)?>(initialState: nil)

        init(patience: Double) {
            deadline = .now() + patience
            running.enter()
        }

        func end(_ status: Int32, _ output: Data) {
            result.withLock { $0 = (status, output) }
            running.leave()
        }

        /// What came of it; nil when it has not ended by its deadline.
        func wait() -> (status: Int32, output: Data)? {
            _ = running.wait(timeout: deadline)
            return result.withLock { $0 }
        }

        func waitForEnd() { running.wait() }
    }

    /// The one that is running, so that ones that hang do not pile up.
    private final class Runs: Sendable {
        private let state = OSAllocatedUnfairLock<Run?>(initialState: nil)

        var running: Run? { state.withLock { $0 } }

        /// The one that is running, or else a new one.
        func shared(_ start: @Sendable (_ ended: @escaping @Sendable () -> Void) -> Run?) -> Run? {
            state.withLock { state in
                if let run = state { return run }
                // One that ends at once waits here for the lock.
                state = start { self.state.withLock { $0 = nil } }
                return state
            }
        }
    }
}
