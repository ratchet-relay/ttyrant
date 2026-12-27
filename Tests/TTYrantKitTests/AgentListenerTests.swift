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
        #expect(listen(dead, 1) == 0)
        close(dead)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(AgentListener.process(listeningAt: path) == nil)

        let listener = try AgentListener(path: path) { _, _ in }
        defer { listener.stop() }
        #expect(AgentListener.process(listeningAt: path) == getpid())
    }

    /// Reopened right after a quit, the app must not yield to the copy that is going.
    @Test func aListenerThatIsQuittingIsWaitedFor() throws {
        let path = socketPath()
        let listener = try AgentListener(path: path) { _, _ in }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { listener.stop() }
        #expect(AgentListener.process(listeningAt: path, patience: 5) == nil)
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
