import AppKit
import SwiftUI
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct MessageBoxTests {
    @Observable final class Page { var isWriting = false }

    private struct PageView: View {
        let page: Page
        let takesFocus: Bool

        var body: some View {
            VStack {
                if page.isWriting {
                    MessageBox(text: .constant(""), placeholder: "Add a comment", font: .body, takesFocus: takesFocus)
                }
            }
            .frame(width: 300, height: 100)
        }
    }

    private func textView(in view: NSView) -> NSTextView? {
        view as? NSTextView ?? view.subviews.lazy.compactMap(textView).first
    }

    /// The review's box is typed in as soon as it opens; the others wait for a click.
    @Test(arguments: [true, false]) func itHasTheKeyboardAtOnceOnlyWhenAsked(takesFocus: Bool) async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = Page()
        window.contentViewController = NSHostingController(rootView: PageView(page: page, takesFocus: takesFocus))
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        page.isWriting = true
        #expect(await waitUntil { window.contentView.flatMap(textView) != nil })
        if takesFocus {
            await waitUntil { window.firstResponder is NSTextView }
        } else {
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect((window.firstResponder is NSTextView) == takesFocus)
    }

    /// Command-Return sends what is written; Return alone starts a new line.
    @Test func onlyCommandReturnSubmits() async throws {
        _ = NSApplication.shared
        var submits = 0
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: MessageBox(text: .constant("Text"), placeholder: "Add a comment", font: .body) { submits += 1 }
                .frame(width: 300, height: 100))
        window.orderBack(nil)
        defer { window.close() }
        await waitUntil { window.contentView.flatMap(textView) != nil }
        let text = try #require(window.contentView.flatMap(textView))
        window.makeFirstResponder(text)
        func pressReturn(_ flags: NSEvent.ModifierFlags) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(event)
        }
        // Until the box knows that it has the keyboard, it hears of no key. So this comes first, and again until it does.
        try await waitUntil {
            try pressReturn(.command)
            return submits > 0
        }
        #expect(submits == 1)
        try pressReturn([])
        #expect(submits == 1)
    }
}
