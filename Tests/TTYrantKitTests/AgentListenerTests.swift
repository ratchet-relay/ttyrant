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

    /// Two instances sharing a state folder: the one that quits must not
    /// take the other's socket with it.
    @Test func stoppingLeavesASocketAnotherInstanceTook() async throws {
        let path = socketPath()
        let first = try AgentListener(path: path) { _, _ in }
        let second = try AgentListener(path: path) { _, _ in }
        defer { second.stop() }
        let taken = AgentListener.identity(at: path)
        first.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(taken != nil)
        #expect(AgentListener.identity(at: path) == taken)
    }
}
