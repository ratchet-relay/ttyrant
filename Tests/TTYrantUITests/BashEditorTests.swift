import AppKit
import SwiftUI
import PostgresDriver
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct BashEditorTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bash = BashEditing()
    private var view: CodeTextView { bash.editor }
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)

    init() throws {
        for folder in ["my app/src", "my apps", "docs"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["deploy.sh", "my app/run.sh", "my app/.hidden"] { try Data().write(to: home.appendingPathComponent(file)) }
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("my app/link"), withDestinationURL: home.appendingPathComponent("docs"))
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.fill(scroll)
        bash.home = home.path
        view.look = .init(font: .monospacedSystemFont(ofSize: 12, weight: .regular), text: .white, colors: EditorColors(Appearance()))
        window.contentView = scroll
        window.makeFirstResponder(view)
    }

    private func type(_ text: String) { view.insertText(text, replacementRange: view.selectedRange()) }
    private func tab() async throws {
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        try await settle()
    }
    /// Waits for the folder being read, which can take long on a busy machine.
    /// The pause is for what must not happen by itself.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(120))
        #expect(await waitUntil { bash.folder?.isReading != true })
    }
    private var titles: [String] { view.completions.completion?.items.map(\.title) ?? [] }

    @Test func tabGoesDownThroughFolders() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var edits = 0
        view.onEdit = { edits += 1 }
        type("cat ~/my")
        try await settle()
        #expect(titles == ["my app/", "my apps/"])
        try await tab()
        #expect(view.string == "cat ~/my\\ app/")
        #expect(titles == ["link/", "run.sh", "src/"])
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await tab()
        #expect(view.string == "cat ~/my\\ app/run.sh" && titles.isEmpty)
        #expect(edits == 3)
        // Undone by itself, and told of.
        view.undoManager?.undo()
        #expect(view.string == "cat ~/my\\ app/" && edits == 4)
        view.completions.close()
    }

    @Test func tabFillsInTheOnlyOneAndIsATabElsewhere() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        type("bash dep")
        try await settle()
        #expect(titles.isEmpty)
        try await tab()
        #expect(view.string == "bash deploy.sh")
        type("\n")
        try await tab()
        #expect(view.string == "bash deploy.sh\n\t")
        type("echo nothing")
        try await tab()
        #expect(view.string.hasSuffix("echo nothing\t"))
        type("\ncd ./d")
        try await settle()
        #expect(titles == ["docs/"])
    }

    /// Whether it is the only one, which is not listed, or the first of some.
    @Test func tabAfterAWholePathIsATab() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        type("cat ~/deploy.sh")
        try await settle()
        #expect(titles.isEmpty)
        try await tab()
        #expect(view.string == "cat ~/deploy.sh\t")
        try Data().write(to: home.appendingPathComponent("docs/a"))
        try Data().write(to: home.appendingPathComponent("docs/ab"))
        type("\ncat ~/docs/a")
        try await settle()
        #expect(titles == ["a", "ab"])
        try await tab()
        #expect(view.string.hasSuffix("\ncat ~/docs/a\t") && titles.isEmpty)
    }

    /// A tab in there would be part of the name.
    @Test func tabGoesPastTheClosingQuoteOfAPath() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        for file in ["docs/a", "docs/ab"] { try Data().write(to: home.appendingPathComponent(file)) }
        func put(_ before: String, _ quote: String) {
            view.string = ""
            type(before + quote)
            view.setSelectedRange(NSRange(location: before.utf16.count, length: 0))
        }
        for quote in ["\"", "'"] {
            // Written already, or completed first. It is the only one.
            for name in ["deploy.sh", "dep"] {
                put("cat \(quote)./\(name)", quote)
                try await tab()
                let whole = "cat \(quote)./deploy.sh\(quote)"
                #expect(view.string == whole && view.selectedRange().location == whole.utf16.count, "\(name)")
                try await tab()
                #expect(view.string == whole + "\t")
            }
            // The first of some that are listed.
            put("cat \(quote)docs/", quote)
            type("a")
            try await settle()
            #expect(titles == ["a", "ab"])
            try await tab()
            let whole = "cat \(quote)docs/a\(quote)"
            #expect(view.string == whole && view.selectedRange().location == whole.utf16.count && titles.isEmpty)
            // After a folder the name goes on.
            put("cat \(quote)./do", quote)
            try await tab()
            #expect(view.string == "cat \(quote)./docs/\(quote)" && view.selectedRange().location == 12)
            #expect(titles == ["a", "ab"])
        }
        view.completions.close()
    }

    @Test func returnIsANewLineAndEscapeSendsTheListAway() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        type("  cat ~/my")
        try await settle()
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(view.string == "  cat ~/my\n  " && !view.completions.isOpen)
        type("cat ~/m")
        try await settle()
        #expect(view.completions.isOpen)
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        type("y")
        try await settle()
        #expect(!view.completions.isOpen)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!view.completions.isOpen)
    }

    /// Functions of the script, then what bash has, then programs.
    @Test func aCommandIsCompleted() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        bash.shellNames = try await names(["dothing", "docker", "git", "git-lfs"], exported: [])
        type("dodge() { :; }\nd")
        #expect(titles == ["dodge", "declare", "dirs", "disown", "do", "done", "docker", "dothing"])
        type("o")
        #expect(titles == ["dodge", "do", "done", "docker", "dothing"])
        type("c")
        #expect(titles == ["docker"])
        try await tab()
        #expect(view.string.hasSuffix("\ndocker") && !view.completions.isOpen)
        // Where it is given something, only paths are.
        type(" do")
        #expect(titles.isEmpty)
        try await tab()
        #expect(view.string.hasSuffix("\ndocker docs/"))
        // One written out already is listed too, and Tab is a tab.
        type("\ncd")
        #expect(titles == ["cd"])
        try await tab()
        #expect(view.string.hasSuffix("\ncd\t") && !view.completions.isOpen)
        // With more that go on from it as well: the list is not opened again.
        type("\ndo")
        #expect(titles == ["dodge", "do", "done", "docker", "dothing"])
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await tab()
        #expect(view.string.hasSuffix("\ndo\t") && !view.completions.isOpen)
        // Filled in at once when asked for the only one, and a tab with none.
        type("\necho a; dot")
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(!view.completions.isOpen)
        try await tab()
        #expect(view.string.hasSuffix("; dothing"))
        type("\nzzz")
        try await tab()
        #expect(view.string.hasSuffix("\nzzz\t"))
        // What was filled in is undone by itself.
        type("\ngit-")
        try await tab()
        #expect(view.string.hasSuffix("\ngit-lfs"))
        view.undoManager?.undo()
        #expect(view.string.hasSuffix("\ngit-"))
        view.completions.close()
    }

    @Test func variablesAndArgumentsAreCompleted() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        bash.shellNames = try await names([], exported: ["HOME", "HOMEBREW_PREFIX"])
        bash.arguments = [
            MacroArgument(name: "Host name", variable: "host", value: .text), MacroArgument(name: "Port", variable: "port", value: .text),
        ]
        type("region=eu\necho $")
        #expect(titles == ["region", "HOME", "HOMEBREW_PREFIX"])
        type("r")
        try await tab()
        #expect(view.string.hasSuffix("echo $region"))
        type(" $home")
        try await tab()
        #expect(view.string.hasSuffix(" $HOME"))
        type(" \"${HOMEB")
        #expect(titles == ["HOMEBREW_PREFIX"])
        try await tab()
        #expect(view.string.hasSuffix("\"${HOMEBREW_PREFIX}"))
        type("\" {$")
        #expect(titles == ["host", "port"] && view.completions.completion?.items.first?.detail == "Host name")
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await tab()
        #expect(view.string.hasSuffix("\" {$port}") && titles.isEmpty)
        // Return is a new line, whatever is offered.
        type(" $H")
        #expect(view.completions.isOpen)
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(view.string.hasSuffix(" $H\n") && !view.completions.isOpen)
        type("# $")
        #expect(titles.isEmpty)
    }

    /// As any list does. It closes with the word: the next one is not asked for.
    @Test func aListThatWasAskedForNarrowsWithEachLetterOfAPlainWord() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        type("cat m")
        try await settle()
        #expect(titles.isEmpty)
        try await tab()
        #expect(titles == ["my app/", "my apps/"])
        type("y")
        try await settle()
        #expect(titles == ["my app/", "my apps/"] && view.string == "cat my")
        type("\\ apps")
        try await settle()
        #expect(titles == ["my apps/"])
        // The next word was not asked for.
        type(" m")
        try await settle()
        #expect(titles.isEmpty && view.string == "cat my\\ apps m")
    }

    /// Option-Escape or F5. Only Tab is a tab where there is nothing.
    @Test func askingWhereNoPathFitsLeavesTheTextAsItIs() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        type("echo nothing")
        view.complete(nil)
        try await settle()
        #expect(view.string == "echo nothing" && titles.isEmpty)
        try await tab()
        #expect(view.string == "echo nothing\t")
    }

    @Test func shiftTabDoesNotOpenTheList() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        for text in ["\tdo", "\tcat ./d"] {
            view.string = text
            view.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
            view.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
            try await settle()
            #expect(view.string == String(text.dropFirst()) && !view.completions.isOpen)
        }
    }

    /// The list is there before the shell has answered, and gets what it says.
    @Test func typingDoesNotWaitForTheShell() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let answer = DispatchSemaphore(value: 0)
        let found = try shell(["docker"], exported: ["FROM_SHELL"])
        let names = ShellNames(fallback: try shell(["dothing"], exported: ["OWN"])) {
            answer.wait()
            return found
        }
        bash.shellNames = names
        type("do")
        #expect(titles == ["do", "done"])
        #expect(await waitUntil { titles == ["do", "done", "dothing"] })
        #expect(names.exported == ["OWN"])
        answer.signal()
        #expect(await waitUntil { titles == ["do", "done", "docker"] })
        #expect(names.exported == ["FROM_SHELL"])
        // Sent away, it does not come back by itself.
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await settle()
        #expect(!view.completions.isOpen)
    }

    @Test func aShellThatFailsLeavesWhatTheAppHas() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let names = ShellNames(fallback: try shell(["docker"], exported: ["OWN"]), lifetimes: (.zero, .zero)) { nil }
        for _ in 0..<2 {
            var isTold = false
            names.refresh(for: view) { isTold = true }
            #expect(await waitUntil { isTold && names.programs == ["docker"] })
            #expect(names.exported == ["OWN"])
        }
    }

    @Test func aProgramInstalledLaterIsFound() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let shell = try shell(["docker"], exported: [])
        let names = ShellNames(fallback: shell, lifetimes: (.seconds(600), .zero)) { nil }
        names.refresh()
        #expect(await waitUntil { names.programs == ["docker"] })
        try program("dothing", in: URL(fileURLWithPath: shell.path[0]))
        #expect(await waitUntil {
            names.refresh()
            return Set(names.programs) == ["docker", "dothing"]
        })
    }

    private func program(_ name: String, in folder: URL) throws {
        try Data().write(to: folder.appendingPathComponent(name))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent(name).path)
    }

    /// One that has these programs, in a folder of its own.
    private func shell(_ programs: [String], exported: [String]) throws -> UserShell {
        let folder = home.appendingPathComponent(".bin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in programs { try program(name, in: folder) }
        var environment = Dictionary(uniqueKeysWithValues: exported.map { ($0, "") })
        environment["PATH"] = folder.path
        var shell = UserShell(environment: environment)
        shell.exported = exported
        return shell
    }

    private func names(_ programs: [String], exported: [String]) async throws -> ShellNames {
        let names = ShellNames(fallback: try shell(programs, exported: exported)) { nil }
        names.refresh()
        #expect(await waitUntil { names.programs.count == programs.count })
        return names
    }

    @Test func eachLineHasItsNumber() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        window.contentView?.layoutSubtreeIfNeeded()
        let numbers = try #require(view.lineNumbers)
        func shown() -> [Int] { numbers.lines(in: view.visibleRect).map(\.number) }
        #expect(shown() == [1])
        // All of the editor takes a click, not only where there is text.
        let scroll = try #require(view.enclosingScrollView)
        for height in [300.0, 500, 200, 300] {
            window.setContentSize(NSSize(width: 600, height: height))
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(view.frame.height == scroll.contentSize.height, "\(height)")
        }
        type("a")
        #expect(shown() == [1])
        type("\n")
        #expect(shown() == [1, 2])
        type("\nb " + String(repeating: "long ", count: 60) + "\nc")
        #expect(shown() == [1, 2, 3, 4])
        let rows = numbers.lines(in: view.visibleRect).map(\.row.minY)
        // However long, a line has one row.
        #expect(abs((rows[3] - rows[2]) - (rows[2] - rows[1])) < 0.5)
        // As wide as the last number, and back again.
        var widths = [numbers.ruleThickness]
        type(String(repeating: "\n", count: 5))
        #expect(numbers.ruleThickness == widths[0])
        type("\n")
        widths.append(numbers.ruleThickness)
        type(String(repeating: "\n", count: 194))
        widths.append(numbers.ruleThickness)
        #expect(widths[0] < widths[1] && widths[1] < widths[2])
        view.scrollToEndOfDocument(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(shown().last == 204 && shown().first! > 100)
    }

    @Test func aLongLineScrollsSideways() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let sql = CodeTextView()
        sql.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let other = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        sql.fill(other)
        for editor in [view, sql] as [NSTextView] {
            let scroll = try #require(editor.enclosingScrollView)
            window.contentView = scroll
            window.makeFirstResponder(editor)
            window.contentView?.layoutSubtreeIfNeeded()
            // The text starts beside the numbers, with nothing to scroll to.
            func expectNothingToScroll(_ when: String) {
                let numbers = scroll.verticalRulerView?.ruleThickness ?? 0
                #expect(numbers > 10 && scroll.contentView.bounds.minX == -numbers, "\(when)")
                #expect(editor.frame.width == scroll.contentSize.width - numbers, "\(when)")
                #expect(scroll.horizontalScroller?.isHidden != false, "\(when)")
            }
            expectNothingToScroll("empty")
            for lines in [1, 12, 120, 2] {
                editor.string = Array(repeating: "ls", count: lines).joined(separator: "\n")
                (editor as? CodeTextView)?.lineNumbers?.textChanged()
                window.contentView?.layoutSubtreeIfNeeded()
                expectNothingToScroll("\(lines) lines")
            }
            editor.string = ""
            #expect(scroll.verticalRulerView is LineNumbers && scroll.rulersVisible)
            editor.insertText("a\n" + String(repeating: "long ", count: 60) + "x", replacementRange: editor.selectedRange())
            editor.scrollRangeToVisible(editor.selectedRange())
            #expect(editor.frame.width > 1500 && scroll.contentView.bounds.minX > 500 && scroll.hasHorizontalScroller)
            // And back to where it starts.
            editor.moveToBeginningOfLine(nil)
            editor.scrollRangeToVisible(editor.selectedRange())
            #expect(scroll.contentView.bounds.minX <= 0)
            let start = editor.firstRect(forCharacterRange: NSRange(location: 2, length: 0), actualRange: nil).minX
            #expect(start >= window.convertToScreen(scroll.convert(scroll.bounds, to: nil)).minX + (scroll.verticalRulerView?.ruleThickness ?? 0))
            // To its end, however wide the window is.
            for width in [900.0, 300, 600] {
                window.setContentSize(NSSize(width: width, height: 300))
                window.contentView?.layoutSubtreeIfNeeded()
                #expect(editor.frame.width > 1500, "\(width)")
            }
            #expect(editor.textLayoutManager == nil)
            editor.string = "a"
            editor.sizeToFit()
            #expect(editor.frame.width == scroll.contentSize.width - scroll.contentView.contentInsets.left)
        }
    }

    /// SwiftUI fills an editor before it has a size.
    @Test func aLongLineStartsBesideTheNumbers() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        for lines in [1, 13] {
            let editor = CodeTextView()
            let scroll = NSScrollView()
            editor.fill(scroll)
            editor.string = Array(repeating: String(repeating: "long ", count: 60), count: lines).joined(separator: "\n")
            editor.sizeToFit()
            editor.lineNumbers?.textChanged()
            let pane = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
            window.contentView = pane
            pane.addSubview(scroll)
            for _ in 0..<2 {
                scroll.setFrameSize(NSSize(width: 600, height: 300))
                pane.layoutSubtreeIfNeeded()
                let numbers = try #require(editor.lineNumbers).ruleThickness
                #expect(editor.frame.width > 700 && numbers > 10)
                #expect(scroll.contentView.bounds.minX == -numbers)
                // Away and back.
                scroll.setFrameSize(.zero)
                pane.layoutSubtreeIfNeeded()
            }
        }
    }

    private func expectListByItsWord(_ editor: NSTextView, _ list: CompletionPopup) throws {
        let start = NSRange(location: try #require(list.completion).range.location, length: 0)
        let word = editor.firstRect(forCharacterRange: start, actualRange: nil).minX
        // Its icon is before the names, which are under the word.
        #expect(abs(try #require(list.frame).minX + 28 - word) < 1)
    }

    /// Typing at the edge scrolls, which is not to close the list.
    @Test func theListStaysWhileTypingScrolls() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        window.contentView?.layoutSubtreeIfNeeded()
        type("a\n" + String(repeating: "long ", count: 60) + "~/")
        try await settle()
        for letter in ["m", "y"] {
            type(letter)
            try await settle()
            #expect(titles == ["my app/", "my apps/"], "\(letter)")
        }
        #expect(view.lineNumbers?.lines(in: view.visibleRect).map(\.number) == [1, 2])
        try expectListByItsWord(view, view.completions)
    }

    @Test func theListOfASQLEditorStaysWhileTypingScrolls() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let editing = SQLEditing()
        let sql = editing.editor
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        sql.fill(scroll)
        sql.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editing.dialect = PostgresDriver().dialect
        sql.colors = EditorColors(Appearance())
        window.contentView = scroll
        window.makeFirstResponder(sql)
        window.contentView?.layoutSubtreeIfNeeded()
        sql.insertText("select " + String(repeating: "1, ", count: 80), replacementRange: sql.selectedRange())
        let before = scroll.contentView.bounds.minX
        defer { #expect(scroll.contentView.bounds.minX > before + 20) }
        for letter in "coalesc" {
            sql.insertText(String(letter), replacementRange: sql.selectedRange())
            #expect(sql.completions.isOpen, "\(letter)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(sql.completions.isOpen, "\(letter), later")
            try expectListByItsWord(sql, sql.completions)
        }
    }
}
