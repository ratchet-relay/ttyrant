import Foundation

/// Reads a script with `bash -n`, which says where its syntax is wrong and
/// runs nothing of it.
public enum BashCheck {
    public struct Problem: Equatable, Sendable {
        /// The line, without the space around it, in UTF-16 units of the script.
        public var range: NSRange
        /// As bash says it.
        public var message: String
        public var isWarning: Bool
    }

    /// The bash that runs a script.
    public enum Interpreter: Equatable, Sendable {
        /// The first one in the `PATH` of the user's shell.
        case inPath
        case at(String)
    }

    /// Nil for a script that something else runs, by its `#!` line.
    public static func interpreter(of script: String) -> Interpreter? {
        guard let words = MacroCommand(text: script).interpreter?.split(separator: " ").map(String.init), let first = words.first
        else { return .inPath }
        if first.hasSuffix("/env") { return words.count > 1 && words[1] == "bash" ? .inPath : nil }
        return first.hasPrefix("/") && first.hasSuffix("/bash") ? .at(first) : nil
    }

    /// What `bash`, a path, finds wrong. Nil when it did not say within
    /// `limit` seconds. Blocks: call it off the main thread.
    public static func problems(in script: String, bash: String, limit: TimeInterval = 5) -> [Problem]? {
        output(for: script, bash: bash, limit: limit).map { problems(said: $0, by: bash, in: script) }
    }

    private static func output(for script: String, bash: String, limit: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bash)
        // `shopt` is not run either, and without this what it allows is an error.
        let allowsPatterns = script.firstMatch(of: /shopt\s+-s[^\n;]*\bextglob\b/) != nil
        process.arguments = ["--norc", "--noprofile"] + (allowsPatterns ? ["-O", "extglob"] : []) + ["-n"]
        // Nothing of the app's own: bash would read the file `BASH_ENV` names.
        // The messages are read below, so they are in English.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C"]
        let (input, errors) = (Pipe(), Pipe())
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let exit = ProcessExit(of: process)
        guard (try? process.run()) != nil else { return nil }
        // As it is run: with these line breaks, and one at the end.
        let sent = Data((script.replacingOccurrences(of: "\r\n", with: "\n") + "\n").utf8)
        let said = exchange(sent, to: input.fileHandleForWriting, from: errors.fileHandleForReading, limit: limit)
        if said == nil { kill(process.processIdentifier, SIGKILL) }
        exit.wait()
        guard let said, process.terminationReason == .exit else { return nil }
        return String(decoding: said, as: UTF8.self)
    }

    /// Writes all of `sent` while reading until the other end closes. Nil when
    /// that takes longer than `limit` seconds. It does both on this thread: work
    /// put on a queue waits for as long as every thread there is taken.
    private static func exchange(_ sent: Data, to input: FileHandle, from output: FileHandle, limit: TimeInterval) -> Data? {
        let (writing, reading) = (input.fileDescriptor, output.fileDescriptor)
        // It stops reading at the first error, which is not to end the app.
        _ = fcntl(writing, F_SETNOSIGPIPE, 1)
        _ = fcntl(writing, F_SETFL, fcntl(writing, F_GETFL) | O_NONBLOCK)
        let deadline = ContinuousClock.now + .seconds(limit)
        let bytes = [UInt8](sent)
        var (written, isWriting) = (0, true)
        var said = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        defer { if isWriting { try? input.close() } }
        while true {
            let left = ContinuousClock.now.duration(to: deadline) / .milliseconds(1)
            guard left > 0 else { return nil }
            // One that is negative is passed over.
            var ends = [
                pollfd(fd: reading, events: Int16(POLLIN), revents: 0),
                pollfd(fd: isWriting ? writing : -1, events: Int16(POLLOUT), revents: 0),
            ]
            let ready = poll(&ends, 2, Int32(clamping: Int(left.rounded(.up))))
            if ready < 0, errno != EINTR { return nil }
            guard ready > 0 else { continue }
            if ends[0].revents != 0 {
                let count = read(reading, &buffer, buffer.count)
                if count == 0 { return said }
                if count > 0 { said.append(contentsOf: buffer[..<count]) } else if errno != EINTR { return nil }
            }
            if ends[1].revents != 0 {
                let count = bytes[written...].withUnsafeBytes { write(writing, $0.baseAddress, $0.count) }
                if count > 0 { written += count }
                let hasFailed = count < 0 && errno != EAGAIN && errno != EINTR
                if hasFailed || written == bytes.count {
                    try? input.close()
                    isWriting = false
                }
            }
        }
    }

    /// The first error and the warnings. What follows an error is the text of
    /// its line, or comes of it.
    static func problems(said output: String, by bash: String, in script: String) -> [Problem] {
        var found: [Problem] = []
        for said in output.split(separator: "\n") where said.hasPrefix(bash + ": line ") {
            guard let (_, number, text) = said.dropFirst(bash.count).wholeMatch(of: /: line (\d+): (.*)/)?.output,
                var line = Int(number)
            else { continue }
            let isWarning = text.hasPrefix("warning: ")
            if !isWarning, found.contains(where: { !$0.isWarning }) { continue }
            // Where what is not closed opens says more than where the script ends.
            if let start = text.firstMatch(of: /(?:command on|here-document at) line (\d+)/).flatMap({ Int($0.output.1) }) { line = start }
            guard let range = range(ofLine: line, in: script) else { continue }
            found.append(Problem(range: range, message: String(isWarning ? text.dropFirst(9) : text), isWarning: isWarning))
        }
        return found
    }

    /// A line counted from 1, or the last one before it with something in it.
    static func range(ofLine line: Int, in script: String) -> NSRange? {
        let units = Array(script.utf16)
        func isSpace(_ unit: UInt16) -> Bool { unit == 32 || (9...13).contains(unit) }
        var (start, last, number) = (0, NSRange?.none, 1)
        while start <= units.count, number <= max(line, 1) {
            let end = units[start...].firstIndex(of: 10) ?? units.count
            if let first = units[start..<end].firstIndex(where: { !isSpace($0) }),
                let final = units[start..<end].lastIndex(where: { !isSpace($0) }) {
                last = NSRange(location: first, length: final + 1 - first)
            }
            (start, number) = (end + 1, number + 1)
        }
        return last
    }
}
