import Testing
@testable import DatabaseDriver

@Suite struct ErrorPositionTests {
    @Test(arguments: [true, false]) func aPositionInAScriptIsOneInAStatement(isAtomic: Bool) throws {
        let script = TableScript(statements: ["DROP 'é👍🏽'", "CREATE it"], isAtomic: isAtomic)
        for (index, statement) in script.statements.enumerated() {
            for position in 1...(statement.unicodeScalars.count + 1) {
                let found = try #require(script.statement(at: script.position(position, inStatement: index)))
                #expect(found == (index, position))
            }
        }
        let scalars = Array(script.sql.unicodeScalars)
        #expect(scalars[script.position(1, inStatement: 1) - 1] == "C")
        #expect(script.statement(at: scalars.count + 5) == nil && script.statement(at: 0) == nil)
        if isAtomic { #expect(script.statement(at: 2) == nil) }
    }

    @Test func anErrorMovesToTheStatementItStandsFor() {
        func moved(_ position: Int?) -> Int? {
            DatabaseError(kind: .query, message: "", position: position)
                .moved(from: "CREATE FUNCTION `check`() x", to: "CREATE FUNCTION shop.f() x").position
        }
        #expect(moved(nil) == nil && moved(3) == 3 && moved(19) == 17)
        #expect(moved(27) == 26 && moved(28) == 27)
    }
}
