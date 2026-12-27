import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct CodeCheckingTests {
    /// Finds every `bad`, once it is let to.
    private final class Checker: CodeChecker {
        var asked: [String] = []
        var isHeld = false
        func check(_ text: String) async -> [CodeFinding]? {
            asked.append(text)
            while isHeld { try? await Task.sleep(for: .milliseconds(2)) }
            let range = (text as NSString).range(of: "bad")
            return range.length == 0 ? [] : [CodeFinding(range: range, message: "It is bad")]
        }
    }

    private let view = CodeTextView()
    private let checker = Checker()

    init() {
        view.checking.pause = .milliseconds(20)
        view.language = EditorLanguage(id: "test", checker: checker)
    }

    private var marked: [NSRange] { view.problems.shown.map(\.range) }
    private func type(_ text: String, at location: Int) {
        view.setSelectedRange(NSRange(location: location, length: 0))
        view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    @Test func aMarkMovesWithTheTextUntilTheNextCheck() async {
        view.string = "one\nbad\ntwo"
        #expect(await waitUntil { marked == [NSRange(location: 4, length: 3)] })
        checker.isHeld = true
        type("xx", at: 0)
        #expect(marked == [NSRange(location: 6, length: 3)])
        type("y", at: 9)
        #expect(marked == [NSRange(location: 6, length: 3)])
        type("z", at: view.string.utf16.count)
        #expect(marked == [NSRange(location: 6, length: 3)])
        // Written into, it is as long as that makes it.
        type("--", at: 7)
        #expect(marked == [NSRange(location: 6, length: 5)])
        // The check says that it is gone.
        checker.isHeld = false
        #expect(await waitUntil { marked.isEmpty })
    }

    @Test func onlyAPauseIsCheckedAndAnOldAnswerIsDropped() async {
        view.string = "a"
        #expect(await waitUntil { checker.asked == ["a"] })
        for (place, letter) in "bcd".enumerated() { type(String(letter), at: place + 1) }
        #expect(await waitUntil { checker.asked == ["a", "abcd"] })
        checker.isHeld = true
        view.string = "bad"
        #expect(await waitUntil { checker.asked.last == "bad" })
        view.string = "good"
        checker.isHeld = false
        #expect(await waitUntil { checker.asked.last == "good" })
        await view.checking.task?.value
        #expect(marked.isEmpty)
    }

    @Test func aScriptIsCheckedByTheBashOfTheShell() async throws {
        let names = ShellNames(fallback: .fallback()) {
            UserShell.fallback(environment: ["PATH": "/bin:/usr/bin"])
        }
        let bash = BashEditing()
        bash.editor.checking.pause = .zero
        bash.shellNames = names
        bash.editor.string = "echo a\nfi\n"
        #expect(await waitUntil { bash.editor.problems.shown.map(\.range) == [NSRange(location: 7, length: 2)] })
        #expect(bash.editor.problems.shown.first?.message == "syntax error near unexpected token `fi'")
        bash.editor.string = "#!/usr/bin/python3\nfi\n"
        await bash.editor.checking.task?.value
        #expect(bash.editor.problems.shown.isEmpty)
    }

    @Test func nothingIsMarkedWhereTheBashIsNotKnown() async {
        let names = ShellNames(fallback: .fallback()) { nil }
        #expect(await names.program("bash") == nil)
    }
}
