import Foundation

/// Runs git.
public enum Git {
    /// The system's git: an app started from the Dock has no `PATH` of the
    /// user's to look in.
    public static let executable = "/usr/bin/git"

    /// What a git command printed, or nil when it failed or could not run.
    /// `accepting` names the exit codes that are not failures; `environment`
    /// is added to the process's own.
    public static func run(
        _ arguments: [String], in directory: String, accepting: Set<Int32> = [0], environment extra: [String: String] = [:]
    ) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        // Only looking: never take the index lock from under a git the user
        // or Claude is running, and never write the index, which would also
        // wake our own file watcher.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["LC_ALL"] = "C"
        environment.merge(extra) { _, new in new }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        return accepting.contains(process.terminationStatus) ? data : nil
    }
}
