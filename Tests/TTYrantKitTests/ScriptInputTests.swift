import Foundation
import Testing

extension Pipe {
    /// Hands a script that was started with this pipe as its standard input all
    /// of that input. A script may exit without reading it, as the hooks do
    /// outside a pane: writing to it then would end the whole test run with
    /// SIGPIPE, or with an exception from `write(_:)`.
    func giveInput(_ input: String) throws {
        _ = fcntl(fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try fileHandleForWriting.close()
    }
}

@Suite struct ScriptInputTests {
    @Test func aScriptThatExitedWithoutReadingLeavesTheTestsRunning() throws {
        let script = Process(), input = Pipe()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        script.standardInput = input
        try script.run()
        // Gone before anything is written, every time.
        script.waitUntilExit()
        try input.giveInput("{}")
        #expect(script.terminationStatus == 0)
    }
}
