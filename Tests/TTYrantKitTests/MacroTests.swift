import Foundation
import Testing
@testable import TTYrantKit

@Suite struct MacroTests {
    private func argument(
        _ value: MacroArgument.Value = .text, _ variable: String = "a", required: Bool = false, flag: String? = nil
    ) -> MacroArgument {
        MacroArgument(id: variable, name: "Value", variable: variable, value: value, isRequired: required, flag: flag)
    }

    private func filled(_ text: String, _ arguments: [MacroArgument], _ values: [String: String]) -> String {
        MacroCommand(text: text, arguments: arguments).filled(values, home: "/Users/me")
    }

    @Test func aValueIsQuotedForWhereItGoes() {
        for (text, expected) in [
            ("x --v={$a}", "x --v='$b \"c\"'"), ("x \"-{$a}-\"", "x \"-\\$b \\\"c\\\"-\""), ("x '{$a}'", "x '$b \"c\"'"),
            ("cat <<E\n{$a}\nE", "cat <<E\n\\$b \"c\"\nE"), ("cat <<'E'\n{$a}\nE\nx {$a}", "cat <<'E'\n$b \"c\"\nE\nx '$b \"c\"'"),
            ("x \"$(y {$a})\"", "x \"$(y '$b \"c\"')\""), ("# it's {$a}\nx {$a}", "# it's $b \"c\"\nx '$b \"c\"'"),
            ("x $(case y in (y) z;; y) z;; esac; w {$a}) \"{$a}\"", "x $(case y in (y) z;; y) z;; esac; w '$b \"c\"') \"\\$b \\\"c\\\"\""),
        ] {
            #expect(filled(text, [argument()], ["a": "$b \"c\""]) == expected)
            #expect(MacroCommand(text: text, arguments: [argument()]).problem(argument()) == nil, "\(text)")
        }
        #expect(filled("x {$a}", [argument()], ["a": "55"]) == "x 55")
        #expect(filled("x {$a}>f", [argument()], ["a": "2"]) == "x '2'>f")
        #expect(filled("x --v={$a}", [argument()], [:]) == "x --v=''")
        #expect(filled("x {$a} \"{$a}/y\"", [argument()], ["a": "~/my files"]) == "x '/Users/me/my files' \"/Users/me/my files/y\"")
        #expect(filled("x {$a}\r\ny", [argument()], ["a": "{$a}"]) == "x '{$a}'\ny")
    }

    @Test func codeAndSwitchesGoInAsTheyAre() {
        #expect(filled("x \"{$a}\" {$a}", [argument(.shell)], ["a": "$HOME"]) == "x \"$HOME\" $HOME")
        let dry = argument(.flag, flag: "--dry-run")
        #expect(filled("x {$a} y", [dry], ["a": MacroArgument.on]) == "x --dry-run y")
        #expect(filled("x {$a} y", [dry], [:]) == "x  y")
        #expect(MacroCommand(text: "x {$a}").problem(argument(.flag, flag: " ")) != nil)
    }

    @Test func aSecretIsNamedAndNeverWritten() {
        let command = MacroCommand(
            text: "x {$u} {$t} \"a{$p}\" <<E\n{$p}\nE", arguments: [argument(.text, "u"), argument(.secret, "t"), argument(.secret, "p")])
        let values = ["u": "me", "t": "s3cret", "p": "~/pa ss"]
        #expect(command.filled(values) == "x me \"$TTYRANT_SECRET_1\" \"a${TTYRANT_SECRET_2}\" <<E\n${TTYRANT_SECRET_2}\nE")
        #expect(command.environment(values) == ["TTYRANT_SECRET_1": "s3cret", "TTYRANT_SECRET_2": "~/pa ss"])
        #expect(command.environment(["t": "x"]) == ["TTYRANT_SECRET_1": "x", "TTYRANT_SECRET_2": ""])
    }

    @Test func placesThatWouldBreakTheQuotesAreRefused() {
        func problem(_ text: String, _ value: MacroArgument.Value = .text) -> String? {
            MacroCommand(text: text).problem(argument(value))
        }
        for text in [
            "x \\{$a}", "x ${$a}", "x \"\\{$a}\"", "x `y {$a}`", "x \"`y {$a}`\"", "x ${y:-{$a}}", "x $'{$a}'", "x $y{$a}", "x \"$y{$a}\"",
            "#!/usr/bin/env python3\nprint({$a})",
        ] {
            #expect(problem(text) != nil, "\(text)")
            #expect(problem(text, .secret) != nil, "\(text)")
            #expect(problem(text, .shell) == nil, "\(text)")
        }
        for text in ["x '{$a}'", "x <<\\E\n{$a}\nE"] { #expect(problem(text) == nil && problem(text, .secret) != nil) }
        for text in ["x ${y}{$a}", "x \"${y}{$a}\"", "x \\\\{$a}", "#!/bin/zsh -f\nx {$a}", "#!/usr/bin/env bash\nx {$a}", "# `{$a}`\nx"] {
            #expect(problem(text) == nil, "\(text)")
        }
    }

    private static let nasty = [
        "it's 55", "$HOME", "$(echo no)", "`echo no`", "a;b", "*", "=ls", "!!", "a\\", "\\'", "\\\\'", "'\u{301}x", "\"", "-n", "~", "é ü",
        "#x", "{a,b}", "", "\\$x", "E", "&& no",
    ]

    /// The real shells are asked, not our idea of them.
    @Test(arguments: ["/bin/bash", "/bin/sh", "/bin/zsh", "/opt/homebrew/bin/bash"], [MacroArgument.Value.text, .secret])
    func shellsPassValuesOnUnchanged(_ shell: String, _ value: MacroArgument.Value) throws {
        guard FileManager.default.isExecutableFile(atPath: shell) else { return }
        let arguments = Self.nasty.indices.map { argument(value, "v\($0)") }
        let values = Dictionary(uniqueKeysWithValues: Self.nasty.enumerated().map { ("v\($0.offset)", $0.element) })
        var lines: [String] = []
        for argument in arguments {
            let place = argument.placeholder
            lines.append("printf '%s\\n' --v=\(place) \"<\(place)>\" \"$(printf '%s' \(place))|\"")
            if value == .text { lines.append("printf '%s\\n' '<\(place)>'") }
            lines.append("cat <<END; cat <<-'STOP'\n<\(place)>\nEND\n\tit's \"\n\tSTOP")
        }
        let command = MacroCommand(text: lines.joined(separator: "\n"), arguments: arguments)
        #expect(arguments.allSatisfy { command.problem($0) == nil })
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", command.filled(values, home: "/Users/me")]
        process.environment = ProcessInfo.processInfo.environment.merging(command.environment(values)) { $1 }
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        // A secret is passed on as it is, its tilde too.
        let expected = Self.nasty.map { value == .text && $0 == "~" ? "/Users/me" : $0 }
        #expect(text == expected.map { "--v=\($0)\n<\($0)>\n\($0)|\n" + (value == .text ? "<\($0)>\n" : "") + "<\($0)>\nit's \"\n" }.joined())
    }

    @Test func partsOfAScriptAreMarked() {
        func marks(_ text: String) -> [String] {
            BashText(text).marks.map { "\($0.kind) \((text as NSString).substring(with: $0.range))" }
        }
        #expect(marks("é😀.sh --out='a b' -v {$v} \"$HOME/{$v}\" # {$v}") == [
            "command é😀.sh", "flag --out", "string 'a b'", "flag -v", "placeholder {$v}", "string \"$HOME/{$v}\"", "variable $HOME",
            "placeholder {$v}", "comment # {$v}", "placeholder {$v}",
        ])
        // A `$(…)` in a string is code, which the string's mark leaves out.
        #expect(marks("echo \"a $(ls /tmp) b\"") == ["command echo", "string \"a ", "string  b\"", "variable $(", "command ls"])
        #expect(marks("echo \"$(echo \"x\")\"") == [
            "command echo", "string \"", "string \"", "variable $(", "command echo", "string \"x\"",
        ])
        #expect(marks("echo \"a $(ls") == ["command echo", "string \"a ", "variable $(", "command ls"])
        #expect(marks("cat <<EOF\na $(b c) (d)\nEOF\n") == [
            "command cat", "string EOF", "string a ", "string  (d)\nEOF\n", "variable $(", "command b",
        ])
        #expect(marks("echo \"a ${x} $((1 + 2)) `ls` (b)\"") == [
            "command echo", "string \"a ${x} $((1 + 2)) `ls` (b)\"", "variable ${x}", "variable $((1 + 2))", "variable `ls`",
        ])
        #expect(marks("for f in a b; do\n  X=1 ls | wc\ndone") == [
            "keyword for", "keyword in", "keyword do", "variable X", "command ls", "command wc", "keyword done",
        ])
        #expect(marks("cat <<E && ls\n$x\nE\npwd") == [
            "command cat", "string E", "command ls", "string $x\nE\n", "variable $x", "command pwd",
        ])
    }

    @Test func wordsThatSetAVariable() {
        func read(_ text: String) -> [String] {
            let script = BashText(text)
            return script.marks.filter { $0.kind == .variable }.map { (text as NSString).substring(with: $0.range) } + ["|"]
                + script.variables
        }
        #expect(read("a=1 _b9+=2 c=") == ["a", "_b9+", "c", "|", "a", "_b9", "c"])
        for text in ["9a=1", "a+", "a+b=1", "a", "é=1", "-a=1", "=1", "a[1", "a[1]x=2"] { #expect(read(text) == ["|"], "\(text)") }
        #expect(read("export a b=1 c[1]=2 d[x]+=3 e[1] f+ g[1 9h i-j=1") == ["|", "a", "b", "c", "d", "e"])
        // The shell reads the sign, and leaves the accent to the value.
        #expect(read("a=\u{301}") == ["a", "|", "a"])
    }

    /// Half-written text is what the editor has most of the time.
    @Test func anyTextCanBeRead() {
        let whole = "x \"$(a `b` ${c:-'d'} $((1+2)))\" <<-'E' $'f\\'' {$g} \\\n\tE\ncase h in i) j;; esac; k() { l; }"
        for end in whole.indices {
            for part in [whole[..<end], whole[end...]] {
                let length = part.utf16.count
                #expect(BashText(String(part)).marks.allSatisfy { NSMaxRange($0.range) <= length })
            }
        }
        for deep in ["(", "$(", "\"$(", "$((", "${", "`"] { _ = BashText(String(repeating: deep, count: 20_000)) }
    }

    @Test func valuesAreChecked() {
        #expect(argument(required: true).problem(with: "") != nil)
        #expect(argument().problem(with: "") == nil)
        #expect(argument(.flag, required: true).problem(with: "") == nil)
        for value in ["a\nb", "a\r\nb", "a\tb", "\u{1b}[A", "\u{3}"] {
            #expect(argument().problem(with: value) != nil)
            #expect(argument(.shell).problem(with: value) != nil)
        }
    }

    @Test func theFileKeepsMacrosAndSkipsWhatItCannotRead() throws {
        let macro = Macro(name: "Deploy", command: MacroCommand(text: "a\nb {$a}", arguments: [argument(.flag, flag: "-v")]))
        var saved = SavedMacros([macro])
        #expect(SavedMacros(json: saved.encoded()) == saved)
        #expect(SavedMacros(json: nil).macros.isEmpty)
        var object = try #require(try JSONSerialization.jsonObject(with: saved.encoded()) as? [String: Any])
        object["macros"] = [["id": 5]] + (try #require(object["macros"] as? [Any]))
        #expect(SavedMacros(json: try JSONSerialization.data(withJSONObject: object)) == saved)

        #expect(saved.duplicate(macro.id)?.name == "Deploy copy")
        #expect(saved.duplicate(macro.id)?.name == "Deploy copy 2")
        saved.remove(macro.id)
        #expect(saved.macros.count == 2)
    }

    @Test func commandsOfTheFirstVersionBecomeScripts() throws {
        var file = try #require(try JSONSerialization.jsonObject(with: Data(#"""
            {"macros": [
              {"id": "1", "name": "A", "start": "run", "command": {"script": "cd ~/a && ~/b@1/c", "arguments": []}},
              {"id": "2", "name": "B", "command": {"script": "~/my bin/x", "arguments": [
                {"id": "a", "name": "User id", "template": "--id={$value}", "value": "secret", "isRequired": true},
                {"id": "b", "name": "User id", "template": "-v", "value": "text", "isRequired": false},
                {"id": "c", "name": "", "template": "get pods", "value": "text", "isRequired": true}]}},
              {"id": "3", "name": "C", "query": {"connection": "c", "text": "select 1", "arguments": []}}, 5]}
            """#.utf8)) as? [String: Any])
        #expect(FileFormat.macros.currentVersion == 2)
        try FileFormat.macros.migrations[0](&file)
        let macros = SavedMacros(json: try JSONSerialization.data(withJSONObject: file)).macros
        #expect(macros.map(\.id) == ["1", "2", "3"])
        #expect(macros[0].text == "cd ~/a && ~/b@1/c" && macros[0].start == .run)
        #expect(macros[1].text == "~/'my bin/x' --id={$user_id} {$user_id_2} get pods")
        #expect(macros[1].arguments == [
            MacroArgument(id: "a", name: "User id", variable: "user_id", value: .secret),
            MacroArgument(id: "b", name: "User id", variable: "user_id_2", value: .flag, isRequired: false, flag: "-v"),
        ])
        #expect(macros[2].text == "select 1")
    }

    @Test func aMacroNeedsANameAndAScript() {
        #expect(!Macro().canBeSaved)
        #expect(!Macro(name: "A").canBeSaved)
        #expect(Macro(name: "A", command: MacroCommand(text: "ls")).canBeSaved)
        #expect(!Macro(name: "A", command: MacroCommand(text: "ls {$a}")).canBeSaved)
        #expect(Macro(name: "A", command: MacroCommand(text: "ls {$a}", arguments: [argument()])).canBeSaved)
        #expect(!Macro(name: "A", command: MacroCommand(text: "ls `{$a}`", arguments: [argument()])).canBeSaved)
        #expect(MacroCommand(text: "#! /usr/bin/env python3\nx").interpreter == "/usr/bin/env python3")
        for text in ["ls", "# !/bin/sh", "#!\nls"] { #expect(MacroCommand(text: text).interpreter == nil) }
        #expect(Macro(command: MacroCommand(text: "#!/bin/sh\n\n# note\n  ls\n")).summary == "ls")
    }
}
