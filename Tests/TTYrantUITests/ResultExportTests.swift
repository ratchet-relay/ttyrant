import DatabaseDriver
import Testing
@testable import TTYrantUI

@MainActor struct ResultExportTests {
    let result = QueryResult(
        columns: [
            .init(name: "id", typeName: "int4"), .init(name: "note", typeName: "text"),
            .init(name: "ok", typeName: "bool"), .init(name: "doc", typeName: "jsonb"), .init(name: "id", typeName: "numeric"),
        ],
        rows: [
            ["1", "plain", "t", #"{"b": 1, "a": [true, null]}"#, "1.50"],
            ["-2", "a, \"quoted\"\nline", "f", nil, "NaN"],
        ])

    @Test func writesCSVQuotingOnlyWhatNeedsIt() {
        #expect(ResultExport.csv(result) == """
            id,note,ok,doc,id\r
            1,plain,t,"{""b"": 1, ""a"": [true, null]}",1.50\r
            -2,"a, ""quoted""
            line",f,,NaN\r

            """)
    }

    @Test func writesJSONKeepingKindsAndColumnOrder() {
        #expect(ResultExport.json(result) == """
            [
              {
                "id": 1,
                "note": "plain",
                "ok": true,
                "doc": {"b": 1, "a": [true, null]},
                "id_2": 1.50
              },
              {
                "id": -2,
                "note": "a, \\"quoted\\"\\nline",
                "ok": false,
                "doc": null,
                "id_2": "NaN"
              }
            ]

            """)
        #expect(ResultExport.json(QueryResult(columns: result.columns, rows: [])) == "[]\n")
    }

    @Test func laysOutJSONInItsOwnOrder() {
        #expect(QueryText.prettyJSON(#"{"z":[1,{"s":"a,{b}\"c"}],"e":{},"l":[]}"#) == """
            {
              "z": [
                1,
                {
                  "s": "a,{b}\\"c"
                }
              ],
              "e": {},
              "l": []
            }
            """)
        #expect(QueryText.prettyJSON("not { json") == "not { json")
    }
}
