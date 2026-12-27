import AppKit
import os
@testable import SwiftTerm
import Testing

/// When a typed key's echo is drawn: at once, not at the display's next refresh.
@MainActor
@Suite struct TypingDelayTests {
    /// A driver whose display refreshes only when told to, and which has just drawn.
    @MainActor private final class Display {
        let source = ManualTickSource()
        let driver: FrameDriver
        var drawn = 0
        let start: UInt64 = 1_000_000_000

        init() async {
            driver = FrameDriver(tickSource: source)
            driver.onTick = { [weak self] in self?.drawn += 1 }
            driver.signal.markOutput(now: start)
            await waitUntil { self.drawn == 1 }
        }
    }

    @Test func aKeySoonAfterAnotherIsDrawnWithoutARefresh() async {
        let display = await Display()
        #expect(display.source.isRunning)
        display.driver.signal.noteInput()
        display.driver.signal.markOutput(now: display.start + 40_000_000)
        #expect(await waitUntil { display.drawn == 2 })
    }

    /// A spinner or a status line: the rest of a repaint may come a moment
    /// after its first piece, and both belong in one frame.
    @Test func aProgramThatRepaintsOnATimerWaitsForTheRefresh() async throws {
        let display = await Display()
        for repaint in 1...3 {
            let time = display.start + UInt64(repaint) * 100_000_000
            display.driver.signal.markOutput(now: time)
            try await Task.sleep(for: .milliseconds(20))
            #expect(display.drawn == repaint)
            display.driver.signal.markOutput(now: time + 1_000_000)
            display.source.tick()
            #expect(display.drawn == repaint + 1)
        }
    }

    /// Only the first output after a key counts as its echo.
    @Test func aKeyDrawsOnlyTheNextOutputAtOnce() async throws {
        let display = await Display()
        display.driver.signal.noteInput()
        display.driver.signal.markOutput(now: display.start + 40_000_000)
        #expect(await waitUntil { display.drawn == 2 })
        display.driver.signal.markOutput(now: display.start + 140_000_000)
        try await Task.sleep(for: .milliseconds(50))
        #expect(display.drawn == 2)
    }

    /// Typing in a terminal goes the way that `noteInput` listens to.
    @Test func whatIsTypedInTheViewCountsAsInput() async {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.send(txt: "x")
        #expect(view.frameSignal.awaitsEcho)
        view.feed(text: "x")
        #expect(!view.frameSignal.awaitsEcho)
    }

    @Test func outputThatKeepsComingWaitsForTheRefresh() async throws {
        let display = await Display()
        display.driver.signal.noteInput()
        for millisecond in 1...100 {
            display.driver.signal.markOutput(now: display.start + UInt64(millisecond) * 1_000_000)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(display.drawn == 1)
        display.source.tick()
        #expect(display.drawn == 2)
    }

    /// A blinking cursor's controller, which counts the frames it asks for.
    private func blinkingCursor() -> (MetalRedrawState, MetalCursorBlinkController, OSAllocatedUnfairLock<Int>) {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let state = MetalRedrawState()
        state.configure { asked.withLock { $0 += 1 } }
        let controller = MetalCursorBlinkController(redrawState: state, interval: 3600)
        _ = state.setCursorBlinkWanted(true)
        controller.apply(shouldBlink: true)
        return (state, controller, asked)
    }

    @Test func aKeyAsksForNoFrameWhileTheCursorShows() async throws {
        let (state, controller, asked) = blinkingCursor()
        controller.resetAfterInput()
        try await Task.sleep(for: .milliseconds(100))
        #expect(asked.withLock { $0 } == 0)
        #expect(state.cursorBlinkOn && controller.isRunning)
        controller.shutdown()
    }

    /// At a password prompt no echo brings a frame.
    @Test func aHiddenCursorComesBackByItselfALittleLater() async {
        let (state, controller, asked) = blinkingCursor()
        state.toggleCursorBlink()
        controller.resetAfterInput()
        #expect(state.cursorBlinkOn)
        #expect(asked.withLock { $0 } == 0)
        #expect(await waitUntil { asked.withLock { $0 } == 1 })
        controller.shutdown()
    }
}
