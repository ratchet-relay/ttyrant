import AppKit
import Foundation
import Testing
import SwiftTerm
@testable import SwiftTermEngine
import TerminalEngine

@MainActor
@Suite struct SwiftTermEngineTests {
    private final class Sink: TerminalEngineDelegate {
        var sent: [UInt8] = []
        var directories: [String] = []
        var titles: [String] = []
        var bells = 0
        var calledOffTheMainThread = false
        private func note() { if !Thread.isMainThread { calledOffTheMainThread = true } }
        func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>) { note(); sent += bytes }
        func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int) {}
        func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String) { note(); titles.append(title) }
        func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?) {}
        func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String) {}
        func terminalEngine(_ engine: any TerminalEngine, didReceive event: ShellEvent) {}
        func terminalEngineDidRingBell(_ engine: any TerminalEngine) { note(); bells += 1 }
        func terminalEngine(_ engine: any TerminalEngine, didRequestOpenDirectory path: String) { directories.append(path) }
    }

    /// A pane's output is parsed on its own queue, so a flood does not hold
    /// up the main thread. What the engine reports must still arrive on it.
    @Test func outputFedOffTheMainThreadIsReportedOnIt() async throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        // A title, a bell, and a question the terminal answers (where is the cursor).
        let output = Array("\u{1b}]0;from afar\u{07}\u{07}\u{1b}[6n".utf8)
        await withCheckedContinuation { fed in
            DispatchQueue(label: "engine-test.output").async {
                engine.feed(output[...])
                fed.resume()
            }
        }
        for _ in 0..<200 where sink.titles.isEmpty || sink.bells == 0 || sink.sent.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sink.titles == ["from afar"])
        #expect(sink.bells == 1)
        #expect(String(decoding: sink.sent, as: UTF8.self) == "\u{1b}[1;1R")
        #expect(!sink.calledOffTheMainThread)
    }

    /// With nothing selected, copy must leave the pasteboard alone: a program
    /// that draws its own selection has already put its text there.
    @Test func copyWithNoSelectionLeavesThePasteboardAlone() {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        let before = NSPasteboard.general.changeCount
        engine.copySelection()
        #expect(NSPasteboard.general.changeCount == before)
        #expect(sink.sent.isEmpty)
    }

    @Test func aMatchIsFoundCountingUpFromTheBottom() throws {
        let engine = SwiftTermEngine()
        let view = try #require(engine.view as? TerminalView)
        var output = ""
        for letter in ["A", "B", "C"] {
            output += "> yes \(letter)\r\n"
            output += String(repeating: "reply\r\n", count: 60)
        }
        engine.feed(ArraySlice(output.utf8))
        let pattern = #"^\s*[>❯›]\s+yes\s\w"#
        #expect(engine.revealMatch(of: [pattern], skipping: 0))
        #expect(view.getSelection() == "> yes C")
        #expect(engine.revealMatch(of: [pattern], skipping: 2))
        #expect(view.getSelection() == "> yes A")
        // Past the top it does not wrap around: it says there is no such match.
        #expect(!engine.revealMatch(of: [pattern], skipping: 3))
        // The next pattern is tried when the first finds nothing.
        #expect(engine.revealMatch(of: [#"^nothing"#, #"^> yes B"#], skipping: 0))
        #expect(view.getSelection() == "> yes B")
    }

    @Test func aFinishedSelectionIsCopiedOnlyWhenTheSettingIsOn() {
        // The test writes the real clipboard; put back what was there.
        let pasteboard = NSPasteboard.general
        let kept = pasteboard.string(forType: .string)
        defer {
            if let kept {
                pasteboard.clearContents()
                pasteboard.setString(kept, forType: .string)
            }
        }
        let engine = SwiftTermEngine()
        engine.feed(ArraySlice("copy me".utf8))
        engine.selectAll()

        var before = pasteboard.changeCount
        engine.mouseSelectionEnded()
        #expect(pasteboard.changeCount == before)

        engine.setCopiesOnSelect(true)
        engine.mouseSelectionEnded()
        #expect(pasteboard.changeCount != before)
        #expect(pasteboard.string(forType: .string)?.contains("copy me") == true)

        // A click with nothing selected leaves the clipboard alone.
        let empty = SwiftTermEngine()
        empty.setCopiesOnSelect(true)
        before = pasteboard.changeCount
        empty.mouseSelectionEnded()
        #expect(pasteboard.changeCount == before)
    }

    @Test func copyWithNoSelectionGoesToAProgramThatReadsKittyKeys() {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        engine.feed(ArraySlice("\u{1b}[>1u".utf8))
        sink.sent = []
        let before = NSPasteboard.general.changeCount
        engine.copySelection()
        #expect(NSPasteboard.general.changeCount == before)
        #expect(String(decoding: sink.sent, as: UTF8.self) == "\u{1b}[99;9u")
    }

    /// A Command-clicked directory is ours to open (in a new tab), not Finder's.
    @Test func aClickedDirectoryIsHandedToTheApp() throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let view = try #require(engine.view as? TerminalView)
        engine.requestOpenLink(source: view, link: directory.absoluteString, params: [:])
        #expect(sink.directories == [directory.path])
    }
}
