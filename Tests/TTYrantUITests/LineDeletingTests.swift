import AppKit
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct LineDeletingTests {
    /// Presses Command-Delete at `|` until the text is empty or stays, and
    /// says how it was after each.
    private func presses(_ marked: String, in view: NSTextView, most: Int = 10) -> [String] {
        let cursor = (marked as NSString).range(of: "|").location
        view.allowsUndo = true
        view.string = marked.replacingOccurrences(of: "|", with: "")
        view.setSelectedRange(NSRange(location: cursor, length: 0))
        var found: [String] = []
        for _ in 0..<most {
            view.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:)))
            let now = (view.string as NSString).replacingCharacters(in: view.selectedRange(), with: "|")
            if now == found.last { break }
            found.append(now)
        }
        return found
    }

    @Test func commandDeleteTakesWholeLinesFromTheStartOfOne() {
        for view in [BashTextView(), QueryTextView()] as [NSTextView] {
            view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            // The ones below move up, and then it goes up.
            #expect(presses("a\n|b\nc\nd", in: view) == ["a\n|c\nd", "a\n|d", "|a", "|"])
            #expect(presses("a\n  b\n|", in: view) == ["a\n|  b", "|a", "|"])
            #expect(presses("|a\n\nb", in: view) == ["|\nb", "|b", "|"])
            #expect(presses("a\r\n|b\r\nc", in: view) == ["a\r\n|c", "|a", "|"])
            #expect(presses("|", in: view) == ["|"])
            // Inside a line it is as ever, and then at its start.
            #expect(presses("a\nbc|d\ne", in: view) == ["a\n|d\ne", "a\n|e", "|a", "|"])
            #expect(presses("a\n  |b", in: view) == ["a\n|b", "|a", "|"])
            // What is selected goes, and no more.
            view.string = "a\nbcd\ne"
            view.setSelectedRange(NSRange(location: 2, length: 2))
            view.deleteToBeginningOfLine(nil)
            #expect(view.string == "a\nd\ne")
        }
    }

    /// As the Edit menu asks for it: of the view, and then of the window,
    /// which knows nothing of an editor's own undo manager.
    @Test func theMenuUndoesEachPressByItself() {
        let (bash, query, own) = (BashTextView(), QueryTextView(), QueryTextView())
        own.ownUndoManager = UndoManager()
        for view in [bash, query, own] as [NSTextView] {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            (view as? BashTextView)?.fill(scroll)
            (view as? QueryTextView)?.fill(scroll)
            let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            window.makeFirstResponder(view)
            func press(_ selector: String) {
                _ = view.tryToPerform(Selector((selector)), with: nil)
                // The end of the key's event, which ends what is undone as one.
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            for (cursor, texts) in [(2, ["a\nbcd\ne", "a\ne", "a", ""]), (4, ["a\nbcd\ne", "a\nd\ne", "a\ne", "a"])] {
                view.string = texts[0]
                view.undoManager?.removeAllActions()
                view.setSelectedRange(NSRange(location: cursor, length: 0))
                for text in texts.dropFirst() {
                    press("deleteToBeginningOfLine:")
                    #expect(view.string == text)
                }
                for text in texts.dropLast().reversed() {
                    press("undo:")
                    #expect(view.string == text)
                }
                press("redo:")
                #expect(view.string == texts[1])
            }
            view.string = ""
            view.undoManager?.removeAllActions()
            view.insertText("ls", replacementRange: view.selectedRange())
            press("undo:")
            #expect(view.string.isEmpty)
        }
    }

    @Test func aTextThatCannotBeEditedStays() {
        let view = QueryTextView()
        view.isEditable = false
        #expect(presses("|a\nb", in: view) == ["|a\nb"])
    }
}
