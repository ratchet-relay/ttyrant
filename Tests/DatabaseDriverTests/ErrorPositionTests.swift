import Testing
@testable import DatabaseDriver

@Suite struct ErrorPositionTests {
    @Test(arguments: [true, false], ["BEGIN", "BEGIN TRANSACTION"]) func aPositionInAScriptIsOneInAStatement(isAtomic: Bool, start: String) throws {
        let script = TableScript(statements: ["DROP 'é👍🏽'", "CREATE it"], isAtomic: isAtomic, start: start)
        #expect(script.sql.hasPrefix(isAtomic ? start + ";\n" : "DROP"))
        for (index, statement) in script.statements.enumerated() {
            for position in 1...(statement.unicodeScalars.count + 1) {
                let found = try #require(script.statement(at: script.position(position, inStatement: index)))
                #expect(found == (index, position))
            }
        }
        let scalars = Array(script.sql.unicodeScalars)
        // What ends a statement is past its end, and so is the end of all of it.
        for (index, statement) in script.statements.enumerated() {
            let end = statement.unicodeScalars.count + 1
            let found = try #require(script.statement(at: script.position(end + 1, inStatement: index)))
            #expect(found == (index, end))
        }
        if !isAtomic {
            let found = try #require(script.statement(at: scalars.count + 1))
            #expect(found == (1, "CREATE it".count + 1))
        }
        #expect(scalars[script.position(1, inStatement: 1) - 1] == "C")
        #expect(script.statement(at: scalars.count + 5) == nil && script.statement(at: 0) == nil)
        if isAtomic { #expect(script.statement(at: 2) == nil) }
    }

    @Test func aStatementThatIsAtomicByItselfHasNothingAroundIt() throws {
        let script = TableScript(statements: ["CREATE it"], isAtomic: true, start: "")
        #expect(script.sql == "CREATE it;\n" && script.position(3, inStatement: 0) == 3)
        #expect(try #require(script.statement(at: 3)) == (0, 3))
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
