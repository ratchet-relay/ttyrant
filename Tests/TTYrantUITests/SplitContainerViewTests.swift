import AppKit
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct SplitContainerViewTests {
    private func makeTab() -> (SplitContainerView, TerminalPane, NSWindow) {
        let pane = TerminalPane(directory: nil)
        let container = SplitContainerView(pane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = container
        window.layoutIfNeeded()
        return (container, pane, window)
    }

    @Test func splittingSharesTheTabBetweenBothPanes() {
        let (container, first, window) = makeTab()
        let second = TerminalPane(directory: nil)
        container.split(.right, adding: second)
        window.layoutIfNeeded()

        #expect(container.orderedPanes.count == 2)
        #expect(first.view.frame.width > 300 && first.view.frame.width < 600)
        #expect(second.view.frame.width > 300 && second.view.frame.width < 600)
        container.orderedPanes.forEach { $0.terminate() }
    }

    @Test func closingOneOfTwoPanesGivesTheSurvivorTheWholeTab() {
        let (container, first, window) = makeTab()
        let second = TerminalPane(directory: nil)
        container.split(.right, adding: second)
        window.layoutIfNeeded()

        #expect(container.close(second))
        window.layoutIfNeeded()

        #expect(container.orderedPanes.count == 1)
        #expect(first.view.superview === container)
        #expect(first.view.frame == container.bounds, "survivor frame \(first.view.frame), tab \(container.bounds)")
        first.terminate()
    }

    @Test func closingAPaneInANestedSplitKeepsTheOthersVisible() {
        let (container, first, window) = makeTab()
        let second = TerminalPane(directory: nil)
        container.split(.right, adding: second)
        let third = TerminalPane(directory: nil)
        container.split(.down, adding: third)
        window.layoutIfNeeded()

        #expect(container.close(third))
        window.layoutIfNeeded()

        #expect(container.orderedPanes.count == 2)
        for pane in [first, second] {
            #expect(pane.view.frame.width > 300 && pane.view.frame.height > 500, "pane frame \(pane.view.frame)")
        }
        #expect(!container.close(first) || !container.close(second))
    }
}
