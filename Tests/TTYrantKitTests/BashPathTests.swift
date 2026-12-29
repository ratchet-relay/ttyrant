import Foundation
import Testing
@testable import TTYrantKit

@Suite struct BashPathTests {
    /// `|` is the cursor.
    private func path(_ marked: String) -> BashPath? {
        let cursor = (marked as NSString).range(of: "|").location
        return BashPath.at(cursor, in: marked.replacingOccurrences(of: "|", with: ""), home: "/h")
    }

    @Test func thePathAtTheCursorIsFound() {
        for (text, directory, typed) in [
            ("cat /etc/ho|", "/etc", "ho"), ("cat /|", "/", ""), ("~/bi|", "/h", "bi"), ("cat ~/my\\ bin/a\\ b|", "/h/my bin", "a b"),
            ("cat \"/a b/c|\"", "/a b", "c"), ("cat '/a b/c d|", "/a b", "c d"), ("cat ~/'a b/c|'", "/h/a b", "c"), ("cat de|", "/h", "de"),
            ("./de|", "/h", "de"), ("x --out=/a/b|", "/a", "b"), ("OUT=~/a/b|", "/h/a", "b"), ("x \"$(cat /a/b|)\"", "/a", "b"),
            ("x > /a/b|", "/a", "b"), ("cat \"~/a|", "/h/~", "a"), ("x && /a/b| c", "/a", "b"), ("if /a/é|", "/a", "é"), ("cat a/|b", "/h/a", ""),
        ] {
            let found = path(text)
            #expect(found?.directory == directory && found?.typed == typed, "\(text): \(String(describing: found))")
        }
        for text in [
            "de|", "cat |", "# /a/b|", "cat $x/b|", "cat {$x}/b|", "cat \"$x/b|", "cat /a/*/b|", "cat ~you/b|", "cat ~|", "x --out=~/a|",
            "cat <<E\n/a/b|", "x `|",
        ] { #expect(path(text) == nil, "\(text)") }
    }

    @Test func aRelativePathIsFromTheLastFolderGoneTo() {
        for (text, directory) in [
            ("cd ~/a && cat ./b|", "/h/a"), ("cd /x\ncd 'y z'; cat b/|", "/x/y z/b"), ("cd /x; cd; cat ./b|", "/h"), ("(cd /x); cat ./b|", "/h"),
            ("cd /x\ncd ../y\ncat ./b|", "/x/../y"), ("cd ./b|", "/h"), ("cd -P /x; cat ./b|", "/x"),
        ] { #expect(path(text)?.directory == directory, "\(text)") }
        for text in ["cd $x; cat ./b|", "cd {$x} && cat ./b|", "cd /x; cd -; cat ./b|"] { #expect(path(text) == nil, "\(text)") }
        #expect(path("cd $x; cat /a/b|") != nil)
        #expect(path("cd /a/b|")?.takesOnlyFolders == true && path("cat /a/b|")?.takesOnlyFolders == false)
        #expect(path("cat b|")?.isPlainWord == true && path("cat ./b|")?.isPlainWord == false && path("cat .b|")?.isPlainWord == false)
    }

    /// Bash itself is asked whether the file it finds is the one.
    @Test func aWholeNameIsWrittenForTheShell() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("a b \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["plain.txt", "a b", "it's", "$HOME", "a\"b", "`x`", "a;b&c|d", "*", "#x", "~", "{a,b}", "back\\slash", "é", "a=b", "!x", "-n"]
        for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        for name in names {
            for start in [folder.path.replacingOccurrences(of: " ", with: "\\ ") + "/", "\"\(folder.path)/", "'\(folder.path)/"] {
                let text = "cat \(start)"
                let path = try #require(BashPath.at(text.utf16.count, in: text))
                guard let written = path.written(name, isFolder: false) else {
                    #expect(name == "it's" && start.hasPrefix("'"))
                    continue
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = ["-c", (text as NSString).replacingCharacters(in: path.range, with: written)]
                let output = Pipe()
                process.standardOutput = output
                try process.run()
                #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == name)
                process.waitUntilExit()
            }
        }
        #expect(path("cat \"/a/|\"")?.written("b", isFolder: false, before: "\"") == "b")
        #expect(path("cat \"/a/|\"")?.isClosed(before: "\"") == true && path("cat \"/a/|")?.isClosed(before: nil) == false)
        #expect(path("cat \"/a/|'")?.isClosed(before: "'") == false && path("cat /a/|\"")?.isClosed(before: "\"") == false)
        #expect(path("cat \"/a/|\"")?.written("b", isFolder: true) == "b/")
        #expect(path("cat \"de|")?.written("de p", isFolder: false) == "\"de p\"")
        #expect(path("cat /a/|")?.written("a\nb", isFolder: false) == nil)
    }
}
