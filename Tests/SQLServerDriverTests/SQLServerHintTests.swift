import CFreeTDS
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

    @Test func onlyServersBefore2016HaveNoDetails() {
        func isOld(_ version: String, _ edition: String = "3") -> Bool { SQLServerConnection.isBefore2016(version: version, edition: edition) }
        #expect(isOld("12.0.6024.0") && isOld("11.0.7001.0") && !isOld("13.0.4001.0") && !isOld("17.0.1000.7") && !isOld(""))
        // Azure says 12 whatever it has.
        #expect(!isOld("12.0.2000.8", "5"))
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

    /// Seen on Azure: three sign-ins of 10 seconds each ended so, and the next one got in.
    @Test func aSignInHeldWhileADatabaseWakesSaysToTryAgain() throws {
        func hint(_ host: String) throws -> String? {
            let said = Said()
            said.hearLibrary(Int32(SYBETIME), "timed out", reason: 0)
            let error = try SQLServerEndpoint(ConnectionSettings(["host": host, "user": "me"])).failure(said)
            #expect(error.message == "\(host):1433 did not answer in time.")
            return error.hint
        }
        #expect(try hint("db.database.windows.net") == "The database may be waking up. Try again in a minute.")
        #expect(try hint("db.example.test") == nil)
    }

    /// Only then is the current database all there is to list. After a failure that passes, the others are still there.
    @Test func aRefusalIsToldFromAFailureThatPasses() throws {
        for number: Int32 in [4060, 916, 18456, 40615] { #expect(SQLServerConnection.isRefusal(try failure(ofSignIn: number))) }
        for number: Int32 in [40613, 40501, 10928] { #expect(!SQLServerConnection.isRefusal(try failure(ofSignIn: number))) }
        #expect(!SQLServerConnection.isRefusal(DatabaseError(kind: .connection, message: "it did not answer in time")))
    }
}
