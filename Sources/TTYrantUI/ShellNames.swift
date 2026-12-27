import Foundation
import TTYrantKit

/// The programs and variables of the user's shell, for completing a script.
/// Asking the shell and reading folders happen off the main thread. Until the
/// shell has answered, and if it never does, there is what the app itself has.
@MainActor
final class ShellNames {
    static let standard = ShellNames(fallback: .fallback()) {
        UserShell.ask(ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
    }

    private(set) var programs: [String] = []
    var exported: [String] { shell.exported }

    private var shell: UserShell
    private let ask: @Sendable () -> UserShell?
    /// How long an answer is good for: the shell's, and that of the folders,
    /// where a program can be installed at any time.
    private let lifetimes: (shell: Duration, programs: Duration)
    private var asked: ContinuousClock.Instant?
    private var read: ContinuousClock.Instant?
    private var isAsking = false
    private var isReading = false
    /// Whether `shell` is what the shell itself said.
    private var hasAnswered = false
    /// Who waits for the shell alone.
    private var waitingForShell: [CheckedContinuation<Void, Never>] = []
    /// Who waits for what is being read. Only the last request of each counts.
    private var waiting: [ObjectIdentifier: @MainActor () -> Void] = [:]

    init(
        fallback: UserShell, lifetimes: (shell: Duration, programs: Duration) = (.seconds(600), .seconds(60)),
        ask: @escaping @Sendable () -> UserShell?
    ) {
        shell = fallback
        self.lifetimes = lifetimes
        self.ask = ask
    }

    /// Reads again what is old. `then` is called for `owner` when there is
    /// something new, and not when nothing had to be read.
    func refresh(for owner: AnyObject? = nil, then: (@MainActor () -> Void)? = nil) {
        if !isAsking, isOld(asked, lifetimes.shell) { askShell() }
        if !isReading, isOld(read, lifetimes.programs) { readPrograms() }
        guard let owner else { return }
        waiting[ObjectIdentifier(owner)] = isAsking || isReading ? then : nil
    }

    /// Where the user's shell finds a program, the one it runs first. Empty
    /// when it has none by that name, and when it does not say what its `PATH` is.
    func places(of name: String) async -> [String] {
        refresh()
        if !hasAnswered, isAsking { await withCheckedContinuation { waitingForShell.append($0) } }
        guard hasAnswered else { return [] }
        let path = shell.path
        // A folder may be on a network.
        return await Task.detached {
            path.map { $0 + "/" + name }.filter {
                var isFolder: ObjCBool = false
                return FileManager.default.isExecutableFile(atPath: $0)
                    && FileManager.default.fileExists(atPath: $0, isDirectory: &isFolder) && !isFolder.boolValue
            }
        }.value
    }

    private func isOld(_ instant: ContinuousClock.Instant?, _ lifetime: Duration) -> Bool {
        instant.map { $0.duration(to: .now) >= lifetime } ?? true
    }

    private func askShell() {
        isAsking = true
        DispatchQueue.global(qos: .userInitiated).async { [ask] in
            let found = ask()
            DispatchQueue.main.async { [self] in
                isAsking = false
                asked = .now
                if found != nil { hasAnswered = true }
                // One that fails now may have answered before.
                if let found, found != shell {
                    let isElsewhere = found.path != shell.path
                    shell = found
                    if isElsewhere, !isReading { readPrograms() }
                }
                tell()
                let waited = waitingForShell
                waitingForShell = []
                for one in waited { one.resume() }
            }
        }
    }

    private func readPrograms() {
        isReading = true
        DispatchQueue.global(qos: .userInitiated).async { [shell] in
            let found = shell.programs()
            DispatchQueue.main.async { [self] in
                isReading = false
                read = .now
                programs = found
                // The shell answered meanwhile.
                if shell.path != self.shell.path { readPrograms() }
                tell()
            }
        }
    }

    private func tell() {
        let all = waiting.values
        // There may be more to come.
        if !isAsking, !isReading { waiting = [:] }
        for then in all { then() }
    }
}
