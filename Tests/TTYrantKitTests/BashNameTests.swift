import Foundation
import Testing
@testable import TTYrantKit

@Suite struct BashNameTests {
    /// `¦` is the cursor.
    private func name(_ marked: String) -> BashName? {
        let cursor = (marked as NSString).range(of: "¦").location
        return BashName.at(cursor, in: marked.replacingOccurrences(of: "¦", with: ""))
    }

    private func offered(_ marked: String, programs: [String] = [], exported: [String] = [], arguments: [String] = []) -> [String] {
        name(marked)?.items(
            programs: programs, exported: exported, arguments: arguments.map { MacroArgument(variable: $0) }
        ).map(\.written) ?? []
    }

    @Test func aCommandIsWrittenWhereOneGoes() {
        for text in [
            "ec¦", "  ec¦", "ls; ec¦", "ls | ec¦", "ls && ec¦", "x=1 ec¦", "x=$(ec¦", "echo \"a $(ec¦", "if ec¦", "if a; then ec¦",
            "for f in a; do ec¦", "f() { ec¦", "function f { ec¦", "function f() { ec¦", "case a in b) ec¦", "case a in b) c;; d) ec¦",
            "case a in b) c;; esac; ec¦", "> file ec¦", "a=(b c); ec¦", "a=(b c) ec¦", "ls\nec¦\nls", "cat <<E\ntext\nE\nec¦", "(ec¦", "ec¦)",
            "# note\nec¦", "diff <(ec¦", "! ec¦", "while ec¦",
        ] {
            let found = name(text)
            #expect(found?.kind == .command && found?.typed == "ec", "\(text): \(String(describing: found))")
        }
        for text in [
            "ls ec¦", "# ec¦", "echo 'ec¦", "echo \"ec¦", "cat <<E\nec¦", "cat <<'E'\nec¦", "ls > ec¦", "> ec¦", "x=ec¦", "a=(ec¦", "a=(b\nec¦",
            "for ec¦", "for f in ec¦", "case ec¦", "case a in ec¦", "case a in b) c;; ec¦", "case a in b | ec¦", "function ec¦", "./ec¦", "a/ec¦",
            "~ec¦", "-ec¦", "ec¦ho", "ec¦/a", "ec¦=1", "\\ec¦", "'e'c¦", "{$ec}ec¦", "diff <(a) ec¦", "#!/usr/bin/env python3\nec¦", "",
        ] where !text.isEmpty { #expect(name(text)?.kind != .command, "\(text)") }
    }

    @Test func aVariableIsWrittenWhereTheShellReadsOne() {
        for (text, typed) in [
            ("echo $¦", ""), ("echo $ab¦", "ab"), ("echo ${¦", ""), ("echo ${ab¦", "ab"), ("echo ${#ab¦", "ab"), ("echo ${!ab¦", "ab"),
            ("echo \"x $ab¦", "ab"), ("echo \"$ab¦\"", "ab"), ("cat <<E\n$ab¦\nE", "ab"), ("echo $((1 + $ab¦", "ab"), ("echo `ls $ab¦", "ab"),
            ("$ab¦", "ab"), ("x=$ab¦", "ab"), ("echo $$$ab¦", "ab"), ("echo \\\\$ab¦", "ab"), ("echo ${x:-$ab¦", "ab"), ("ls > $ab¦", "ab"),
            ("a=(1 $ab¦", "ab"), ("echo é😀 $ab¦", "ab"),
        ] {
            let found = name(text)
            #expect(found?.kind == .variable && found?.typed == typed, "\(text): \(String(describing: found))")
        }
        for text in [
            "# $ab¦", "echo '$ab¦", "echo $'$ab¦", "cat <<'E'\n$ab¦", "echo \\$ab¦", "echo \"\\$ab¦", "echo $$ab¦", "echo $1¦", "echo $1a¦",
            "echo $a¦b", "echo ab¦", "#!/usr/bin/python3\n$ab¦",
        ] { #expect(name(text)?.kind != .variable, "\(text)") }
    }

    @Test func anArgumentIsWrittenWhereAValueCanGo() {
        for text in ["{$¦", "echo {$ab¦", "echo \"{$ab¦", "echo '{$ab¦", "cat <<'E'\n{$ab¦", "{$ab¦}", "#!/usr/bin/python3\n# {$ab¦"] {
            #expect(name(text)?.kind == .argument, "\(text)")
        }
        for text in ["# {$ab¦", "echo `{$ab¦", "echo ${x:-{$ab¦", "echo $'{$ab¦", "echo ${$ab¦", "echo {$a¦b}"] {
            #expect(name(text)?.kind != .argument, "\(text)")
        }
        #expect(offered("echo {$¦", exported: ["HOME"], arguments: ["port", "", "host"]) == ["host}", "port}"])
        #expect(offered("echo {$h¦}", arguments: ["port", "host"]) == ["host"])
        #expect(offered("echo {$¦").isEmpty)
    }

    @Test func functionsComeBeforeWhatBashHasAndPrograms() {
        let script = "do_it() { :; }\nfunction dodge { :; }\nfunction doze () { :; }\ndo¦\ndouble () {\n  :\n}"
        #expect(offered(script, programs: ["cat", "do", "docker", "dodge", "Dot"]) == [
            "do_it", "dodge", "double", "doze", "do", "done", "docker", "Dot",
        ])
        #expect(offered("gi¦", programs: ["egit", "git"]) == ["git"])
        #expect(offered("cd¦") == ["cd"] && offered("c¦").first == "caller")
        // Whatever is written half.
        #expect(offered("echo \"$(do¦\ndouble() { :; }") == ["double", "do", "done"])
    }

    @Test func aFunctionIsOfferedOnceAndOnlyWhenItsNameIsPlain() {
        #expect(offered("zap() { :; }\nzap() { :; }\nzé() { :; }\nz+a() { :; }\nz/b() { :; }\nz¦") == ["z+a", "zap"])
        for name in ["a", "_a", "1", "a.b+@:%-"] { #expect(BashName.isPlain(name), "\(name)") }
        for name in ["", ".a", "-a", "a b", "a/b", "é", "ae\u{301}", "a\n"] { #expect(!BashName.isPlain(name), "\(name)") }
    }

    @Test func variablesOfTheScriptComeBeforeExportedOnes() {
        #expect(offered("b=1\nA=2 c+=3\necho $¦\nd=(1 2)", exported: ["b", "HOME"]) == ["A", "b", "c", "d", "HOME"])
        for (line, names) in [
            ("export a=1 b", ["a", "b"]), ("local -r a", ["a"]), ("declare -a a=(x=1 y)", ["a"]), ("while read -r a b; do", ["a", "b"]),
            ("for a in b; do", ["a"]), ("select a in b; do", ["a"]), ("getopts ab c", ["c"]), ("printf -v a b", ["a"]), ("printf a b", []),
            ("for ((i=0; i<3; i++)); do", ["i"]), ("read a <<< \"$x\"", ["a"]), ("echo a=1", []), ("# a=1", []), ("echo 'a=1'", []),
            ("cat <<E\na=1\nE", []), ("x() { local a=1; }", ["a"]), ("read a > b", ["a"]), ("export a[1]=2", ["a"]),
        ] { #expect(offered("\(line)\necho $¦") == names, "\(line)") }
        // Below a line whose quote or brace is still open too, and in a text of several lines.
        for text in ["echo \"$¦\na=1\nb='2'", "echo ${¦\na=1\nb=2", "cat <<E\n$¦\nc=1\nE\na=1\nb=2", "x \"\n$¦\nc=1\"\na=1\nb=2"] {
            #expect(offered(text).map { $0.trimmingCharacters(in: ["}"]) } == ["a", "b"], "\(text)")
        }
    }

    @Test func aBraceIsClosedOnce() throws {
        #expect(offered("${H¦", exported: ["HOME"]) == ["HOME}"])
        #expect(offered("${H¦}", exported: ["HOME"]) == ["HOME"])
        #expect(offered("$h¦", exported: ["HOME"]) == ["HOME"])
        #expect(try #require(name("é😀 ${H¦")).range == NSRange(location: 6, length: 1))
    }

    /// Half-written text is what the editor has most of the time.
    @Test func anyPlaceCanBeAskedAbout() {
        let text = "x \"$(a `b` ${c:-'d'} $((1+2)))\" <<-'E' $'f\\'' {$g} \\\n\tE\ncase h in i) j;; esac; k() { l; } # 😀é $"
        for cursor in 0...text.utf16.count {
            guard let found = BashName.at(cursor, in: text) else { continue }
            _ = found.items(programs: ["a"], exported: ["b"], arguments: [])
            #expect(NSMaxRange(found.range) == cursor)
        }
    }

    @Test func theCommandsAreThoseOfBash() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "compgen -b; compgen -k"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let all = Set(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init))
        process.waitUntilExit()
        #expect(Set(BashName.builtins) == all.filter { $0.first!.isLetter && $0 != "in" })
    }
}
