import DatabaseDriver
import Testing
@testable import MySQLDriver
@testable import PostgresDriver
@testable import TTYrantUI

@Suite struct SQLFormatterTests {
    private func mysql(_ query: String) -> String { SQLFormatter.format(query, dialect: MySQLDriver().dialect) }
    private func postgres(_ query: String) -> String { SQLFormatter.format(query, dialect: PostgresDriver().dialect) }

    /// All of it on one line, with parentheses around the joins and the condition.
    @Test func whatMySQLGivesBackIsLaidOut() {
        let query = "select `o`.`id` AS `id`,count(0) AS `n, from x` from ((`orders` `o` join `items` `i` on((`i`.`order_id` = `o`.`id`))) left join `notes` `t` on((`t`.`id` = `o`.`id`))) where ((`o`.`id` > 5) and (`o`.`note` = 'a, b from c')) group by `o`.`id`,`o`.`note` having (count(0) > 5) order by `o`.`id` limit 5"
        #expect(mysql(query) == """
            select `o`.`id` AS `id`,
                count(0) AS `n, from x`
            from ((`orders` `o`
                join `items` `i` on ((`i`.`order_id` = `o`.`id`)))
                left join `notes` `t` on ((`t`.`id` = `o`.`id`)))
            where ((`o`.`id` > 5)
                and (`o`.`note` = 'a, b from c'))
            group by `o`.`id`,`o`.`note`
            having (count(0) > 5)
            order by `o`.`id`
            limit 5
            """)
    }

    @Test func aQueryInAQueryIsIndented() {
        #expect(postgres("WITH a AS (SELECT 1 AS x), b AS (SELECT 2) SELECT x FROM a WHERE x IN (SELECT 1 FROM b WHERE true) AND x BETWEEN 1 AND 2 UNION ALL SELECT 3") == """
            WITH a AS (
                SELECT 1 AS x
            ),
            b AS (
                SELECT 2
            )
            SELECT x
            FROM a
            WHERE x IN (
                SELECT 1
                FROM b
                WHERE true
            )
                AND x BETWEEN 1 AND 2
            UNION ALL
            SELECT 3
            """)
    }

    @Test func queriesInParenthesesAreJoinedOnTheirOwnLines() {
        #expect(postgres("(SELECT 1) EXCEPT SELECT 2") == "(\n    SELECT 1\n)\nEXCEPT\nSELECT 2")
    }

    @Test func aCaseIsUnderItsColumn() {
        #expect(postgres("SELECT id, CASE WHEN id > 1 AND id < 5 THEN 'a' ELSE 'b' END AS size FROM t") == """
            SELECT id,
                CASE
                    WHEN id > 1 AND id < 5 THEN 'a'
                    ELSE 'b'
                END AS size
            FROM t
            """)
    }

    /// Words that start a clause elsewhere.
    @Test func whatOnlyLooksLikeAClauseStays() {
        for query in [
            "SELECT extract(year FROM at)", "SELECT a IS DISTINCT FROM b", "SELECT t.limit",
            "SELECT string_agg(a, ',' ORDER BY b)", "SELECT rank() WITHIN GROUP (ORDER BY a)",
            "SELECT sum(a) OVER (PARTITION BY b ORDER BY c ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)",
        ] {
            #expect(postgres(query) == query)
        }
        #expect(postgres("SELECT 1 FROM a JOIN b ON left(a.x, 1) = b.x") == "SELECT 1\nFROM a\n    JOIN b ON left(a.x, 1) = b.x")
    }

    @Test func textThatIsNoQueryDoesNoHarm() {
        for text in ["", ")", "((", "END )) AND", "select 'open", "SELECT 1 -- why\nFROM a", "é ( , ) select ;"] {
            #expect(postgres(text).filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace })
        }
        #expect(postgres("SELECT 1 -- why\nFROM a") == "SELECT 1 -- why\nFROM a")
    }
}
