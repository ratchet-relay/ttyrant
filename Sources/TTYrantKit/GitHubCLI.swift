import Foundation

/// GitHub's `gh` tool, which pull requests are looked up with.
public struct GitHubCLI: Sendable {
    /// How `gh` stands, and so whether pull requests can be looked up.
    public enum Standing: String, Equatable, Sendable {
        case missing, signedOut, ready
        /// It is there, but GitHub did not answer, so nothing is known of
        /// its sign-in.
        case unreachable

        /// The command that puts it right, when one does.
        public var remedy: String? {
            switch self {
            case .missing: "brew install gh"
            case .signedOut: "gh auth login"
            case .ready, .unreachable: nil
            }
        }
    }

    /// The folders `gh` is looked for in, in order.
    public var places: [String]

    public init(places: [String]) {
        self.places = places
    }

    /// The user's own: an app started from the Dock has no `PATH` of theirs
    /// to look in. A debug build looks only in `TTYRANT_GH_DIR` when that is
    /// set, so a missing `gh` can be tried on a machine that has one.
    public static let standard: GitHubCLI = {
        let environment = ProcessInfo.processInfo.environment
        #if DEBUG
        if let only = environment["TTYRANT_GH_DIR"] { return GitHubCLI(places: [only]) }
        #endif
        return GitHubCLI(
            places: ["/opt/homebrew/bin", "/usr/local/bin"]
                + (environment["PATH"] ?? "").split(separator: ":").map(String.init))
    }()

    /// Where `gh` is. Looked up each time: it may be installed while the app runs.
    public var tool: String? {
        places.map { $0 + "/gh" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Asks GitHub who is signed in. Not `gh auth status`: that calls the
    /// token invalid when the network is away. Blocking, over the network,
    /// for ten seconds at most.
    public func standing() -> Standing {
        guard tool != nil else { return .missing }
        guard let ran = run(["api", "user", "--hostname", "github.com", "--silent"], in: NSHomeDirectory(), withErrors: true)
        else { return .unreachable }
        switch ran.status {
        case 0: return .ready
        // What `gh` exits with when it has no token at all.
        case 4: return .signedOut
        // A token that has expired or was revoked.
        default: return String(decoding: ran.output, as: UTF8.self).contains("HTTP 401") ? .signedOut : .unreachable
        }
    }

    /// The token `gh` is signed in to github.com with, without asking GitHub
    /// whether it is still good. Blocking.
    public func token() -> String? {
        guard let ran = run(["auth", "token", "--hostname", "github.com"], in: NSHomeDirectory()), ran.status == 0
        else { return nil }
        let token = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Runs `gh`, for ten seconds at most. Nil when it could not be started.
    /// `withErrors` adds what it printed as errors to the output.
    func run(_ arguments: [String], in directory: String, withErrors: Bool = false) -> (status: Int32, output: Data)? {
        guard let tool else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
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
        process.standardError = withErrors ? output : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        return (process.terminationStatus, data)
    }
}
