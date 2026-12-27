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
        // It stops reading at the first error, which is not to end the app.
        let writing = input.fileHandleForWriting
        _ = fcntl(writing.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return nil }
        let end = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: end)
        // As it is run: with these line breaks, and one at the end.
        let sent = Data((script.replacingOccurrences(of: "\r\n", with: "\n") + "\n").utf8)
        DispatchQueue.global(qos: .userInitiated).async {
            try? writing.write(contentsOf: sent)
            try? writing.close()
        }
        let said = errors.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        end.cancel()
        guard process.terminationReason == .exit else { return nil }
        return String(decoding: said, as: UTF8.self)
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
