import Foundation
import Testing
@testable import TTYrantKit

@Suite struct MacroQueryTests {
    private func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    private let query = MacroQuery(
        connection: "c", database: "app", schema: "public",
        text: "select * from t where name = {$name} and n > {$n} and at < {$at} and name <> {$name}",
        arguments: [
            MacroArgument(id: "1", name: "Name", variable: "name"),
            MacroArgument(id: "2", name: "N", variable: "n", value: .number),
            MacroArgument(id: "3", name: "At", variable: "at", value: .sql, isRequired: false),
        ])

    @Test func valuesGoWhereTheirVariablesAre() {
        #expect(
            query.filled(["1": "O'Neil", "2": "5", "3": "now()"], quoted: quoted)
                == "select * from t where name = 'O''Neil' and n > 5 and at < now() and name <> 'O''Neil'")
    }

    @Test func anEmptyOneIsNull() {
        #expect(query.filled(["1": "a", "2": "5"], quoted: quoted).contains("at < NULL"))
    }

    @Test func aValueThatLooksLikeAPlaceStaysAsItIs() {
        #expect(query.filled(["1": "{$n}", "2": "5"], quoted: quoted).hasPrefix("select * from t where name = '{$n}' and n > 5"))
    }

    @Test func onlyNumbersAreNumbers() {
        let number = MacroArgument(name: "n", variable: "n", value: .number)
        for good in ["5", "-5", "+1.5", ".5", "1e9", " 7 ", "1."] { #expect(number.problem(with: good) == nil, "\(good)") }
        for bad in ["1--1", "1 or 1=1", "0x1F", "e", "-", ".", "1;2", "٣", "NaN"] { #expect(number.problem(with: bad) != nil, "\(bad)") }
        // `3 -{$n}` must not become a comment.
        #expect(number.written("-5", quoted: quoted) == "(-5)")
    }

    @Test func variablesWithoutAnArgumentAreFound() {
        var query = query
        query.text += " {$other} {$other} {$1x} $1 {$ y}"
        #expect(query.unknownVariables == ["other"])
        #expect(!Macro(name: "x", query: query).canBeSaved)
        query.text = "select {$name}"
        #expect(Macro(name: "x", query: query).canBeSaved)
    }

    @Test func aVariableBeingWrittenIsNotCompleted() {
        for text in ["a {$", "a {$us"] { #expect(MacroPlaceholder.isBeingWritten(at: text.utf16.count, of: text)) }
        for text in ["a {$us}", "us", "$us", "{$a} us", ""] { #expect(!MacroPlaceholder.isBeingWritten(at: text.utf16.count, of: text)) }
    }

    @Test func onlyWhatAsksNothingCanSkipTheDialog() throws {
        var macro = Macro(id: "x", name: "X", command: MacroCommand(text: "ls"))
        #expect(macro.asksNothing && macro.direct == nil)
        macro.start = .fill
        #expect(macro.direct == .fill)
        #expect(try JSONDecoder().decode(Macro.self, from: JSONEncoder().encode(macro)) == macro)
        macro.command.arguments.append(MacroArgument(name: "b", variable: "b"))
        #expect(macro.direct == nil)
        #expect(Macro(query: query, start: .run).direct == nil)
        #expect(Macro(query: MacroQuery(text: "select 1"), start: .run).direct == .run)
        let unknown = Data(#"{"id":"x","name":"X","command":{"text":"ls","arguments":[]},"start":"later"}"#.utf8)
        #expect(try JSONDecoder().decode(Macro.self, from: unknown).start == .ask)
    }

    @Test func variablesAreMadeFromNames() {
        #expect(MacroArgument.variable(for: "Customer id") == "customer_id")
        #expect(MacroArgument.variable(for: "2nd – name") == "_2nd_name")
        #expect(MacroArgument.variable(for: "é") == "value")
        #expect(query.arguments[0].variableProblem(among: query.arguments) == nil)
        #expect(MacroArgument(variable: "n").variableProblem(among: query.arguments) != nil)
        #expect(MacroArgument(variable: "a b").variableProblem(among: []) != nil)
    }

    @Test func bothKindsAreReadBack() throws {
        let macros = [
            Macro(id: "q", name: "Q", query: query),
            Macro(id: "c", name: "C", command: MacroCommand(text: "ls", arguments: [MacroArgument(id: "a", name: "A", variable: "a", value: .flag, flag: "-a")])),
        ]
        let data = try JSONEncoder().encode(macros)
        #expect(try JSONDecoder().decode([Macro].self, from: data) == macros)
        #expect(macros.map(\.kind) == [.query, .command])
        let old = Data(#"{"id":"x","name":"X","command":{"text":"ls","arguments":[]}}"#.utf8)
        #expect(try JSONDecoder().decode(Macro.self, from: old).command.text == "ls")
    }
}
