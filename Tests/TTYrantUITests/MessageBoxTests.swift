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
        for _ in 0..<30 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(20)) }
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
        try await Task.sleep(for: .milliseconds(100))
        func textView(in view: NSView) -> NSTextView? {
            view as? NSTextView ?? view.subviews.lazy.compactMap(textView).first
        }
        let text = try #require(window.contentView.flatMap(textView))
        window.makeFirstResponder(text)
        try await Task.sleep(for: .milliseconds(100))
        for (flags, expected) in [(NSEvent.ModifierFlags(), 0), (.command, 1)] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(event)
            #expect(submits == expected)
        }
    }
}
