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
        await waitUntil { !sink.titles.isEmpty && sink.bells != 0 && !sink.sent.isEmpty }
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
        await waitUntil { sink.notifications.count >= 2 }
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

    private func engine(width: CGFloat = 600, scrollback: Int = 1_000) -> SwiftTermEngine {
        let engine = SwiftTermEngine()
        engine.setScrollback(scrollback)
        engine.view.setFrameSize(NSSize(width: width, height: 200))
        return engine
    }

    private func feed(_ engine: SwiftTermEngine, _ lines: some Sequence<String>) {
        engine.feed(Array(lines.map { $0 + "\r\n" }.joined().utf8)[...])
    }

    private enum Phase: Int64 { case none = 0, began = 1, changed = 2, ended = 4 }

    /// A trackpad event, or a wheel notch when it is not `precise`.
    private func scroll(
        _ engine: SwiftTermEngine, x: Int32 = 0, y: Int32 = 0, _ phase: Phase = .none, momentum: Bool = false,
        precise: Bool = true, flags: CGEventFlags = []
    ) throws {
        let event = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase.rawValue)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum ? 2 : 0)
        event.flags = flags
        let wheel = try #require(NSEvent(cgEvent: event))
        #expect(wheel.hasPreciseScrollingDeltas == precise)
        engine.view.scrollWheel(with: wheel)
    }

    /// Mouse reports reach the delegate in a later turn of the main queue.
    private func reportsArrive() async {
        await withCheckedContinuation { arrived in DispatchQueue.main.async { arrived.resume() } }
    }

    /// The wheel buttons reported since the last call: 64 up, 65 down, 66 left, 67 right.
    private func wheelButtons(_ sink: Sink) async -> [Int] {
        await reportsArrive()
        defer { sink.sent = [] }
        return String(decoding: sink.sent, as: UTF8.self).split(separator: "\u{1b}[<").compactMap {
            $0.split(separator: ";").first.flatMap { Int($0) }
        }
    }

    @Test func aSidewaysSwipeReachesAProgramThatTakesTheMouse() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        try scroll(engine, x: -30, .began)
        let right = await wheelButtons(sink)
        #expect(!right.isEmpty && right.allSatisfy { $0 == 67 })
        try scroll(engine, .ended)
        // The glide after the fingers lift keeps the axis, however it slants.
        try scroll(engine, x: -10, y: 60, momentum: true)
        let glide = await wheelButtons(sink)
        #expect(!glide.isEmpty && glide.allSatisfy { $0 == 67 })

        try scroll(engine, x: 30, .began)
        let left = await wheelButtons(sink)
        #expect(!left.isEmpty && left.allSatisfy { $0 == 66 })
    }

    @Test func aWheelNotchIsOneReportOnEitherAxis() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        try scroll(engine, x: 1, precise: false)
        try scroll(engine, x: -1, precise: false)
        try scroll(engine, y: 1, precise: false)
        try scroll(engine, y: -1, precise: false)
        #expect(await wheelButtons(sink) == [66, 67, 64, 65])
    }

    @Test func aSlantedScrollStaysOnItsAxis() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        // One stray point sideways first, and a sideways stretch later.
        try scroll(engine, x: 1, .began)
        try scroll(engine, x: 3, y: -40, .changed)
        try scroll(engine, x: 60, y: -20, .changed)
        try scroll(engine, .ended)
        let down = await wheelButtons(sink)
        #expect(!down.isEmpty && down.allSatisfy { $0 == 65 })
    }

    @Test func aSidewaysSwipeDoesNothingElsewhere() async throws {
        let engine = engine(), sink = Sink()
        engine.delegate = sink
        feed(engine, (0..<100).map { "line \($0)" })
        let terminal = try #require(engine.view as? TerminalView)
        let bottom = terminal.scrollPosition
        try scroll(engine, x: 60, .began)
        #expect(terminal.scrollPosition == bottom)
        try scroll(engine, x: 60, y: 40, .changed)
        #expect(terminal.scrollPosition < bottom)
        // A full-screen program without the mouse gets arrow keys, up and down only.
        engine.feed(Array("\u{1b}[?1049h\u{1b}[?1007h".utf8)[...])
        try scroll(engine, x: 60, .began)
        await reportsArrive()
        #expect(sink.sent.isEmpty)
        try scroll(engine, y: 40, .changed)
        await reportsArrive()
        #expect(!sink.sent.isEmpty)
        // Shift keeps the mouse from the program.
        engine.feed(Array("\u{1b}[?1000h\u{1b}[?1006h".utf8)[...])
        sink.sent = []
        try scroll(engine, x: 60, .began, flags: .maskShift)
        await reportsArrive()
        #expect(sink.sent.isEmpty)
    }

    /// Lines are read whole, the newest first, however the reads are cut.
    @Test func linesAreReadWholeAndLeaveTheSelectionAlone() throws {
        let engine = engine()
        let long = String(repeating: "abcdefg ", count: 2_000) + "end"
        feed(engine, (0..<250).map { "line \($0)" } + [long, "界 wide"])
        let terminal = try #require(engine.view as? TerminalView)
        terminal.selectAll()
        let selected = terminal.getSelection()
        let texts = engine.lineReader()().map(\.text).filter { !$0.isEmpty }
        #expect(texts == ["界 wide", long] + (0..<250).reversed().map { "line \($0)" })
        #expect(terminal.getSelection() == selected)
    }

    @Test func aLineReadIsSelectedAndScrolledToAfterMoreOutput() throws {
        let engine = engine()
        feed(engine, (0..<900).map { "line \($0) 界 needle" })
        let terminal = try #require(engine.view as? TerminalView)
        let line = try #require(engine.lineReader()().first { $0.text.hasPrefix("line 500 ") })
        // Enough to push the first lines out: the row now holds another.
        feed(engine, (900..<1_300).map { "line \($0) 界 needle" })
        #expect(engine.reveal(11..<17, of: line))
        #expect(terminal.getSelection() == "needle")
        let row = try #require(engine.lineReader()().first { $0.text == line.text }).row
        #expect(row == line.row)
        #expect(terminal.visibleRowsText(0..<100).contains { $0.hasPrefix("line 500 ") })
        #expect(engine.reveal(5..<8, of: line))
        #expect(terminal.getSelection() == "500")
        // Pushed out altogether: said so, and the selection stays.
        let gone = TerminalLine(text: "line 3 界 needle", row: 3)
        #expect(!engine.reveal(0..<4, of: gone))
        #expect(terminal.getSelection() == "500")
    }

    /// What a search found is yellow with dark text through more output, and
    /// goes back to the selection's own colors at the next key or click.
    @Test func whatASearchFoundIsYellowUntilTheNextKeyOrClick() throws {
        let engine = engine()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = engine.view
        let terminal = try #require(engine.view as? TerminalView)
        let own = [terminal.selectedTextBackgroundColor, terminal.selectedTextForegroundColor]
        let found: [NSColor] = [.findHighlightColor, .black]
        func colors() -> [NSColor] { [terminal.selectedTextBackgroundColor, terminal.selectedTextForegroundColor] }
        #expect(own != found)
        feed(engine, (0..<900).map { "line \($0) needle" })
        let line = try #require(engine.lineReader()().first { $0.text == "line 500 needle" })

        #expect(engine.reveal(9..<15, of: line))
        #expect(colors() == found)
        // More than the scrollback has room for, so the rows move.
        feed(engine, (900..<1_300).map { "line \($0) needle" })
        #expect(colors() == found)
        #expect(terminal.getSelection() == "needle")
        _ = engine.scrollToPrompt(forward: false)
        #expect(colors() == found)

        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 100, y: 100), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}", isARepeat: false, keyCode: 126))
        let left = try mouse(.leftMouseDown), right = try mouse(.rightMouseDown), other = try mouse(.otherMouseDown)
        let ends: [(String, () -> Void)] = [
            ("key", { terminal.keyDown(with: key) }), ("click", { terminal.mouseDown(with: left) }),
            ("right click", { terminal.rightMouseDown(with: right) }), ("middle click", { terminal.otherMouseDown(with: other) }),
            ("select all", { engine.selectAll() }), ("find", { engine.performFind(.showFindInterface) }),
            ("paste", { engine.paste(text: "x") }),
        ]
        for (name, end) in ends {
            #expect(engine.reveal(9..<15, of: line), "\(name)")
            #expect(colors() == found, "\(name)")
            end()
            #expect(colors() == own, "\(name)")
        }

        // Gone from the buffer: nothing is marked.
        #expect(!engine.reveal(0..<4, of: TerminalLine(text: "line 3 needle", row: 3)))
        #expect(colors() == own)
    }

    /// A theme change shows on text already selected, waits behind the yellow
    /// of what a search found, and is what comes back after it.
    @Test func aThemeChangeKeepsTheYellowAndIsWhatComesBackAfterIt() throws {
        let engine = engine()
        let terminal = try #require(engine.view as? TerminalView)
        func colors() -> [NSColor] { [terminal.selectedTextBackgroundColor, terminal.selectedTextForegroundColor] }
        func use(_ selection: NSColor, _ text: NSColor) {
            engine.setColors(
                foreground: .white, background: .black, cursor: nil, selection: selection, selectedText: text, palette: [])
        }
        let found: [NSColor] = [.findHighlightColor, .black]
        feed(engine, (0..<100).map { "line \($0) needle" })
        let line = try #require(engine.lineReader()().first { $0.text == "line 50 needle" })

        // Before a match.
        engine.selectAll()
        use(.blue, .white)
        #expect(colors() == [.blue, .white])
        #expect(terminal.getSelection()?.contains("needle") == true)
        #expect(engine.reveal(8..<14, of: line))
        #expect(colors() == found)

        // During one.
        use(.purple, .white)
        #expect(colors() == found)
        engine.selectAll()
        #expect(colors() == [.purple, .white])

        // After one, and the next match brings back the newest.
        use(.orange, .black)
        #expect(colors() == [.orange, .black])
        #expect(engine.reveal(8..<14, of: line))
        #expect(colors() == found)
        engine.selectAll()
        #expect(colors() == [.orange, .black])
    }

    /// The first colors a terminal gets may come while a match is marked.
    @Test func theFirstColorsSetDuringAMatchWaitForItsEnd() throws {
        let engine = engine()
        let terminal = try #require(engine.view as? TerminalView)
        feed(engine, ["needle"])
        let line = try #require(engine.lineReader()().first { $0.text == "needle" })
        #expect(engine.reveal(0..<6, of: line))
        engine.setColors(
            foreground: .white, background: .black, cursor: nil, selection: .blue, selectedText: .white, palette: [])
        #expect(terminal.selectedTextBackgroundColor == .findHighlightColor)
        engine.selectAll()
        #expect(terminal.selectedTextBackgroundColor == .blue)
        #expect(terminal.selectedTextForegroundColor == .white)
    }

    /// A pane that comes into view takes another width: its lines wrap anew
    /// and are on other rows.
    @Test func aLineReadIsFoundAgainAfterAResize() throws {
        let engine = engine(width: 900)
        let filler = String(repeating: "filler ", count: 14)
        feed(engine, (0..<100).map { "\(filler)\($0) needle" })
        let line = try #require(engine.lineReader()().first { $0.text.hasSuffix(" 40 needle") })
        engine.view.setFrameSize(NSSize(width: 300, height: 200))
        let moved = try #require(engine.lineReader()().first { $0.text == line.text })
        #expect(moved.row != line.row)
        let start = line.text.count - 9
        #expect(engine.reveal(start..<line.text.count, of: line))
        #expect((engine.view as? TerminalView)?.getSelection() == "40 needle")
    }

    @Test func theScrollbackShrinksInPlace() throws {
        let engine = engine()
        feed(engine, (0..<800).map { "line \($0)" })
        let before = engine.lineReader()()
        let line = try #require(before.first { $0.text == "line 750" })
        // A full-screen program is on: what it covers must come back right.
        engine.feed(ArraySlice("$ vim\u{1b}[?1049h\u{1b}[Hfull screen".utf8))
        #expect(engine.lineReader()().filter { !$0.text.isEmpty }.map(\.text) == ["full screen"])
        engine.setScrollback(100)
        engine.feed(ArraySlice("\u{1b}[?1049l done".utf8))
        let after = engine.lineReader()()
        #expect(after.first { !$0.text.isEmpty }?.text == "$ vim done")
        #expect(after.count < 200 && !after.contains { $0.text == "line 600" })
        #expect(after.first { $0.text == "line 750" } == line)
        engine.setScrollback(5_000)
        feed(engine, (0..<1_000).map { "more \($0)" })
        #expect(engine.lineReader()().contains { $0.text == "line 750" })
    }

    /// Reading while output floods in on another thread.
    @Test func outputGoesOnWhileLinesAreRead() async throws {
        let engine = engine()
        let output = Array((0..<100).map { "line \($0) of the flood\r\n" }.joined().utf8)
        async let fed: Void = Task.detached { for _ in 0..<60 { engine.feed(output[...]) } }.value
        let read = engine.lineReader()
        let counts = await Task.detached { (0..<10).map { _ in read().count } }.value
        await fed
        #expect(counts.count == 10)
        #expect(engine.lineReader()().first { !$0.text.isEmpty }?.text == "line 99 of the flood")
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
