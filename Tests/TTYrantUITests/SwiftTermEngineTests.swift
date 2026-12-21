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
        var notifications: [String] = []
        var calledOffTheMainThread = false
        private func note() { if !Thread.isMainThread { calledOffTheMainThread = true } }
        func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>) { note(); sent += bytes }
        func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int) {}
        func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String) { note(); titles.append(title) }
        func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?) {}
        func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String) {
            note()
            notifications.append("\(title)|\(body)")
        }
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

    /// A broadcast bar hands its keys to panes that do not have the
    /// keyboard: each encodes them, and the keyboard stays in the bar.
    @Test func aKeyFromElsewhereIsEncodedHereAndTheKeyboardStays() throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        container.addSubview(engine.view)
        container.addSubview(field)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        // Key, as the app's window is: the field's input context is then the current one.
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.makeFirstResponder(field)
        // A test's window does not become key by itself: make the field's
        // input context the current one, as it is in the app.
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.inputContext?.activate()
        defer { editor.inputContext?.deactivate() }
        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        engine.type(try key("a", 0))
        engine.type(try key("\u{F700}", 126, [.function, .numericPad]))
        engine.type(try key("\u{3}", 8, [.control]))
        engine.type(try key("\r", 36))
        engine.type(try key("\t", 48))
        engine.type(try key("\u{7f}", 51))
        // Left to the menu, which runs it once.
        engine.type(try key("k", 40, [.command]))
        #expect(String(decoding: sink.sent, as: UTF8.self) == "a\u{1b}[A\u{3}\r\t\u{7f}")
        #expect(field.stringValue.isEmpty)
        #expect(window.firstResponder !== engine.view)
    }

    /// What programs ask to show, as iTerm2 (OSC 9) and rxvt (OSC 777)
    /// write it. OSC 9 with a number is one of ConEmu's commands, such as
    /// 9;4 progress, which programs send all the time: not a notification.
    @Test func programsNotificationsReachTheApp() async throws {
        let engine = SwiftTermEngine()
        let sink = Sink()
        engine.delegate = sink
        engine.feed(ArraySlice("\u{1b}]9;4;1;50\u{07}\u{1b}]9;hello\u{07}\u{1b}]777;notify;Build;done; 0 errors\u{1b}\\".utf8))
        for _ in 0..<200 where sink.notifications.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sink.notifications == ["|hello", "Build|done; 0 errors"])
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

    /// A closed tab is drawn again from its transcript: fed to a new
    /// terminal, it reads back the same, colors and all, and a line the
    /// terminal wrapped stays one line.
    @Test func aTranscriptDrawsTheScreenAgain() throws {
        let engine = SwiftTermEngine()
        let long = String(repeating: "word ", count: 30)
        engine.feed(ArraySlice("plain\r\n\u{1b}[1;31mred bold\u{1b}[0m and not\r\n\(long)\r\n界 wide\r\n$ ".utf8))
        let transcript = try #require(engine.transcript(maxLines: 100))
        // The live prompt, where the cursor is, is left to the new shell.
        #expect(!transcript.contains("$"))
        #expect(transcript.contains("\u{1b}[0;1;31mred bold"))
        #expect(transcript.contains(long.trimmingCharacters(in: .whitespaces)))

        let again = SwiftTermEngine()
        again.feed(ArraySlice(transcript.utf8))
        #expect(again.transcript(maxLines: 100) == transcript)
        #expect(SwiftTermEngine().transcript(maxLines: 100) == nil)
        // Only the last lines are kept.
        let last = try #require(engine.transcript(maxLines: 1))
        #expect(last == "\u{1b}[0m界 wide\u{1b}[0m\r\n")
    }

    /// Three commands, each with a prompt mark and more output than fits:
    /// the view steps back through the prompts, then forward to the bottom.
    @Test func theViewStepsBetweenPrompts() {
        let engine = SwiftTermEngine()
        var output = ""
        for command in 1...3 {
            output += "\u{1b}]133;A\u{07}$ run \(command)\r\n\u{1b}]133;C\u{07}"
            for line in 1...60 { output += "output \(command).\(line)\r\n" }
            output += "\u{1b}]133;D;0\u{07}"
        }
        output += "\u{1b}]133;A\u{07}$ "
        engine.feed(ArraySlice(output.utf8))
        let bottom = engine.topRow
        #expect(bottom > 0)

        // Each command took 61 rows: its prompt line and its output.
        #expect(engine.scrollToPrompt(forward: false))
        #expect(engine.topRow == 122)
        #expect(engine.scrollToPrompt(forward: false))
        #expect(engine.topRow == 61)
        #expect(engine.scrollToPrompt(forward: false))
        #expect(engine.topRow == 0)
        #expect(!engine.scrollToPrompt(forward: false))

        #expect(engine.scrollToPrompt(forward: true))
        #expect(engine.topRow == 61)
        #expect(engine.scrollToPrompt(forward: true))
        #expect(engine.scrollToPrompt(forward: true))
        #expect(engine.topRow == bottom)
        #expect(!engine.scrollToPrompt(forward: true))
    }

    /// A shell without the integration leaves no marks: nowhere to go.
    @Test func noMarksMeansNoPromptToStepTo() {
        let engine = SwiftTermEngine()
        engine.feed(ArraySlice(String(repeating: "line\r\n", count: 200).utf8))
        #expect(!engine.scrollToPrompt(forward: false))
        #expect(!engine.scrollToPrompt(forward: true))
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

    /// The find bar shows, a match is selected, find next works with the bar's
    /// field holding the keyboard, and the bar hides again.
    @Test func findShowsTheBarSelectsAndHides() throws {
        let engine = SwiftTermEngine()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = engine.view
        engine.viewDidAttach()
        window.makeFirstResponder(engine.view)
        engine.feed(Array("hello world\r\nhello again\r\nagain and again\r\n".utf8)[...])
        let terminal = try #require(engine.view as? TerminalView)

        engine.performFind(.showFindInterface)
        let bar = try #require(engine.view.subviews.compactMap { $0 as? any TerminalFindBar }.first)
        #expect(!bar.isHidden)
        // The bar has the keyboard now, which is why find actions skip the responder chain.
        #expect((window.firstResponder as? NSView)?.isDescendant(of: engine.view) == true)
        #expect(window.firstResponder !== engine.view)
        bar.searchText = "again"
        terminal.findBar(bar, findNext: true)
        #expect(terminal.getSelection() == "again")

        engine.performFind(.nextMatch)
        #expect(terminal.getSelection() == "again")

        engine.performFind(.hideFindInterface)
        #expect(bar.isHidden)
        #expect(window.firstResponder === engine.view)
    }

    /// A click on the terminal takes the keyboard back from another view. The
    /// click lands on the drawing layer, which cannot hold the keyboard.
    @Test func aClickTakesTheKeyboardBack() throws {
        let engine = SwiftTermEngine()
        let other = NSTextField(frame: NSRect(x: 600, y: 0, width: 200, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        engine.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        container.addSubview(engine.view)
        container.addSubview(other)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        engine.viewDidAttach()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.makeFirstResponder(other)
        #expect((window.firstResponder as? NSView)?.isDescendant(of: engine.view) != true)

        // A test's window is not the key one, so the window would take a click for
        // itself; the click goes to the view it lands on, as it would in the app.
        let point = NSPoint(x: 300, y: 200)
        let hit = try #require(container.hitTest(point))
        #expect(!hit.acceptsFirstResponder)
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        hit.mouseDown(with: down)
        #expect(window.firstResponder === engine.view)
    }
}
