import AppKit
import SwiftUI
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct SettingsListTests {
    private struct Item: Identifiable { let id: String }

    @Observable final class Place {
        var chosen: String
        init(_ chosen: String) { self.chosen = chosen }
    }

    /// Counts the rows that were made.
    private final class Made { var ids: Set<String> = [] }

    private struct Host: View {
        @Bindable var place: Place
        let made: Made

        var body: some View {
            SettingsList(items: (0..<100).map { Item(id: "\($0)") }, chosen: $place.chosen, name: \.id) { item in
                let _ = made.ids.insert(item.id)
                Color.clear.frame(width: 10, height: 10)
            } note: { _, _ in EmptyView() }
        }
    }

    /// Where the row is, from the top of the part of the list in sight.
    private func top(of index: Int, in scroll: NSScrollView) -> CGFloat {
        CGFloat(index) * 44 - scroll.contentView.bounds.minY
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private func open(on chosen: String) throws -> (place: Place, made: Made, host: NSView, scroll: NSScrollView, window: NSWindow) {
        let place = Place(chosen)
        let made = Made()
        let host = NSHostingView(rootView: Host(place: place, made: made).frame(width: 190, height: Self.height))
        host.frame = NSRect(x: 0, y: 0, width: 190, height: Self.height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (place, made, host, try #require(scrollView(in: host)), window)
    }

    private static let height: CGFloat = 440

    @Test func aLongListMakesOnlyTheRowsInSight() async throws {
        let list = try open(on: "0")
        try await Task.sleep(for: .milliseconds(100))
        list.host.layoutSubtreeIfNeeded()
        #expect(list.made.ids.contains("0"))
        #expect(list.made.ids.count < 30)
    }

    /// A row that was not made yet is scrolled to like any other.
    @Test func theChosenRowIsAlwaysInSight() async throws {
        let list = try open(on: "60")
        func isInSight(_ index: Int) -> Bool {
            let top = top(of: index, in: list.scroll)
            return top >= -2 && top + 42 <= Self.height + 2
        }
        func shows(_ index: Int) async throws -> Bool {
            for _ in 0..<100 where !isInSight(index) {
                try await Task.sleep(for: .milliseconds(10))
                list.host.layoutSubtreeIfNeeded()
            }
            return isInSight(index)
        }
        // Opened far down, then to each end, then one row at a time as the arrows go.
        #expect(try await shows(60))
        for index in [99, 0] + Array(1...25) {
            list.place.chosen = "\(index)"
            #expect(try await shows(index), "\(index)")
        }
    }
}
