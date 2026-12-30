import DatabaseDriver
import Testing

@testable import SQLServerDriver

/// What Azure SQL Database says, with what to do about it. Needs no server, so CI runs it too.
@Suite struct SQLServerHintTests {
    private func hint(ofRun number: Int32) throws -> String? {
        let message = Said.Message(number: number, severity: 16, text: "no", procedure: "", line: 1)
        return SQLServerConnection.error(message, in: try #require(SQLServerBatch.batches(in: "use other").first)).hint
    }

    private func failure(ofSignIn number: Int32) throws -> DatabaseError {
        let said = Said()
        said.hear(severity: 14) { .init(number: number, severity: 14, text: "no", procedure: "", line: 1) }
        return try SQLServerEndpoint(ConnectionSettings(["host": "db.example.test", "user": "me"])).failure(said)
    }

    @Test func aRefusedUseSaysWhereToChoose() throws {
        #expect(try hint(ofRun: 40508) == "Choose the database in the tab's menu.")
        #expect(try hint(ofRun: 911) == nil)
    }

    @Test func aPausedDatabaseSaysToTryAgain() throws {
        let paused = try failure(ofSignIn: 40613)
        #expect(paused.hint == "It may be waking up. Try again in a minute.")
        #expect(paused.kind == .connection && paused.code == "40613")
        #expect(try failure(ofSignIn: 18456).hint == nil)
    }

    /// Only then is the current database all there is to list. After a failure that passes, the others are still there.
    @Test func aRefusalIsToldFromAFailureThatPasses() throws {
        for number: Int32 in [4060, 916, 18456, 40615] { #expect(SQLServerConnection.isRefusal(try failure(ofSignIn: number))) }
        for number: Int32 in [40613, 40501, 10928] { #expect(!SQLServerConnection.isRefusal(try failure(ofSignIn: number))) }
        #expect(!SQLServerConnection.isRefusal(DatabaseError(kind: .connection, message: "it did not answer in time")))
    }
}
