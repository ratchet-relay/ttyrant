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
        func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>) { sent += bytes }
        func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int) {}
        func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String) {}
        func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?) {}
        func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String) {}
        func terminalEngine(_ engine: any TerminalEngine, didReceive event: ShellEvent) {}
        func terminalEngineDidRingBell(_ engine: any TerminalEngine) {}
        func terminalEngine(_ engine: any TerminalEngine, didRequestOpenDirectory path: String) { directories.append(path) }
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
