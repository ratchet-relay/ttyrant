import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AgentListenerTests {
    private func socketPath() -> String {
        // Short: a socket's path must fit in `sun_path`.
        "/tmp/ttyrant-listener-\(UUID().uuidString.prefix(8)).sock"
    }

    /// Waits for the listener's cancel handler, which runs on its queue.
    private func settle(_ check: () -> Bool) async throws {
        for _ in 0..<50 where !check() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func stoppingRemovesItsSocket() async throws {
        let path = socketPath()
        let listener = try AgentListener(path: path) { _, _ in }
        #expect(FileManager.default.fileExists(atPath: path))
        listener.stop()
        try await settle { !FileManager.default.fileExists(atPath: path) }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aDeletedSocketFileIsNoticed() throws {
        let path = socketPath()
        let listener = try AgentListener(path: path) { _, _ in }
        defer { listener.stop() }
        #expect(listener.hasSocketFile)
        try FileManager.default.removeItem(atPath: path)
        #expect(!listener.hasSocketFile)
    }

    /// The first keeps the path, and still hears what is sent there.
    @Test func aSecondListenerLeavesTheFirstItsSocket() async throws {
        let path = socketPath()
        let (events, heard) = AsyncStream.makeStream(of: String.self)
        let first = try AgentListener(path: path) { event, _ in heard.yield(event.name) }
        defer { first.stop() }
        let identity = AgentListener.identity(at: path)
        #expect {
            try AgentListener(path: path) { _, _ in }
        } throws: { error in
            guard case AgentListener.Failure.inUse(getpid()) = error else { return false }
            return true
        }
        #expect(AgentListener.identity(at: path) == identity)
        #expect(AgentListener.process(listeningAt: path) == getpid())

        let hook = Process()
        let input = Pipe()
        hook.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        hook.arguments = ["-U", path]
        hook.standardInput = input
        try hook.run()
        input.fileHandleForWriting.write(Data("pane-1\n{\"hook_event_name\":\"Stop\"}".utf8))
        try input.fileHandleForWriting.close()
        hook.waitUntilExit()
        try await Task.sleep(for: .milliseconds(200))
        heard.finish()
        var names: [String] = []
        for await name in events { names.append(name) }
        #expect(names == ["Stop"])
    }

    /// A crash closes the socket and leaves its file.
    @Test func aSocketNobodyAnswersAtIsReplaced() throws {
        let path = socketPath()
        // Bound and never listening: nobody answers at it, as after a crash. One that
        // listened would go on answering after it is closed here whenever a process that
        // another test started meanwhile had inherited it, and nothing keeps a socket from
        // such a process in the same call that makes it.
        let dead = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(dead, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        close(dead)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(AgentListener.process(listeningAt: path) == nil)

        let listener = try AgentListener(path: path) { _, _ in }
        defer { listener.stop() }
        #expect(AgentListener.process(listeningAt: path) == getpid())
    }

    /// A shell that outlives a crashed app may have inherited its socket,
    /// which then still takes calls. That must not keep the app from starting.
    @Test func aSocketOnlyAChildOfADeadCopyHoldsIsReplaced() throws {
        let path = socketPath()
        let copy = Process()
        let output = Pipe()
        copy.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        // `$^F` is the highest descriptor that programs it starts inherit.
        copy.arguments = ["-MIO::Socket::UNIX", "-e", """
            $^F = 255; $| = 1;
            my $s = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 5) or die;
            my $child = fork();
            if (!$child) { open(STDOUT, ">/dev/null"); exec("/bin/sleep", "30"); }
            print $child;
            """, path]
        copy.standardOutput = output
        try copy.run()
        let child = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        copy.waitUntilExit()
        let sleeper = try #require(pid_t(child))
        defer { kill(sleeper, SIGKILL) }

        #expect(AgentListener.process(listeningAt: path) == nil)
        #expect(AgentListener.showRunningCopy(at: path) == nil)
        let listener = try AgentListener(path: path) { _, _ in }
        defer { listener.stop() }
        #expect(AgentListener.process(listeningAt: path) == getpid())
    }

    /// It is asked once, however long the second copy looks whether it goes.
    @Test func aRunningCopyIsAskedOnceToShowItself() async throws {
        let path = socketPath()
        let (shows, asked) = AsyncStream.makeStream(of: Void.self)
        let listener = try AgentListener(path: path, onShow: { asked.yield() }) { event, _ in
            Issue.record("\(event.name) was taken for a report.")
        }
        defer { listener.stop() }
        let copy = AgentListener.showRunningCopy(at: path, patience: 0.5)
        #expect(copy == AgentListener.RunningCopy(process: getpid(), showsItself: true))
        try await Task.sleep(for: .milliseconds(200))
        asked.finish()
        var count = 0
        for await _ in shows { count += 1 }
        #expect(count == 1)
    }

    /// Reopened during a long quit, the app must not yield to the copy that is going.
    @Test func aCopyThatIsQuittingIsWaitedForPastThePatience() throws {
        let path = socketPath()
        let listener = try AgentListener(path: path, onShow: { Issue.record("It is quitting.") }) { _, _ in }
        listener.willQuit()
        DispatchQueue(label: "quit").asyncAfter(deadline: .now() + 0.8) { listener.stop() }
        #expect(AgentListener.showRunningCopy(at: path, patience: 0.1, quitLimit: 10) == nil)
    }

    @Test func aQuitThatHangsIsNotWaitedForForever() throws {
        let path = socketPath()
        let listener = try AgentListener(path: path) { _, _ in }
        defer { listener.stop() }
        listener.willQuit()
        let copy = AgentListener.showRunningCopy(at: path, patience: 0, quitLimit: 0.3)
        #expect(copy == AgentListener.RunningCopy(process: getpid(), showsItself: false))
    }

    @Test func noCopyIsFoundWhereNobodyListens() {
        #expect(AgentListener.showRunningCopy(at: socketPath()) == nil)
    }

    /// Two instances sharing a state folder, the second started after the
    /// socket's file was deleted: the one that quits must not take the
    /// other's socket with it.
    @Test func stoppingLeavesASocketAnotherInstanceTook() async throws {
        let path = socketPath()
        let first = try AgentListener(path: path) { _, _ in }
        try FileManager.default.removeItem(atPath: path)
        let second = try AgentListener(path: path) { _, _ in }
        defer { second.stop() }
        let taken = AgentListener.identity(at: path)
        first.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(taken != nil)
        #expect(AgentListener.identity(at: path) == taken)
    }
}
