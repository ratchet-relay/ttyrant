import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

extension SharedThemeTests {
@MainActor
@Suite(.serialized) struct AccentControlsTests {
    /// The colors the view draws, the one of the most pixels first. A filled
    /// button's fill is drawn only where the window counts as the one in use.
    private func colors(of root: some View) throws -> [NSColor] {
        let view = NSHostingView(rootView: root.padding(10))
        // Never ordered in, so nothing shows on the screen.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 60), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        var counts: [[Int]: Int] = [:]
        for x in 0..<image.pixelsWide {
            for y in 0..<image.pixelsHigh {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                counts[[color.redComponent, color.greenComponent, color.blueComponent].map { Int($0 * 15.99) }, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.map { entry in
            let parts = entry.key.map { CGFloat($0) / 15 }
            return NSColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: 1)
        }
    }

    private func ink(of root: some View) throws -> NSColor { try #require(try colors(of: root).first) }

    private func use(accent: String?) {
        var theme = Theme.standard
        theme.dark.parts[.accent] = accent
        theme.light.parts[.accent] = accent
        var appearance = Appearance()
        appearance.use(theme)
        ChromeColors.shared.follow(appearance)
    }

    private var link: Text {
        var text = AttributedString("A link in the text")
        text.link = URL(string: "https://example.com")
        return Text(text)
    }

    @Test func aFilledButtonsLabelReadsOnTheThemesAccent() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        // As in the window in use: one that was never on screen is not active.
        let button = ReviewButton(reviewed: false) {}.environment(\.controlActiveState, .key)
        // The fill, then the label on it.
        use(accent: nil)
        var drawn = try colors(of: button)
        #expect(drawn.count > 1 && drawn[0].blueComponent > 0.9 && drawn[0].redComponent < 0.5, "\(drawn.prefix(2))")
        #expect(drawn[1].greenComponent > 0.9 && drawn[1].redComponent > 0.9, "\(drawn.prefix(2))")
        // A pale accent, as Catppuccin's: white would not read on it.
        use(accent: "#ffee88")
        drawn = try colors(of: button)
        #expect(drawn.count > 1 && drawn[0].redComponent > 0.9 && drawn[0].blueComponent < 0.8, "\(drawn.prefix(2))")
        #expect(drawn[1].greenComponent < 0.1, "\(drawn.prefix(2))")
        // In a window that is not active macOS draws the fill without the tint, and the label is its own.
        let inactive = try ink(of: ReviewButton(reviewed: false) {}.environment(\.controlActiveState, .inactive))
        #expect(inactive.greenComponent > 0.9 && inactive.blueComponent > 0.9)
    }

    @Test func linksAreInTheThemesAccent() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        // Without one they stay the system's blue for links, not its accent color.
        use(accent: nil)
        #expect(Color.link() == Color(nsColor: .linkColor))
        for drawn in [try ink(of: Button("More in the browser") {}.accentLink()), try ink(of: link.tint(Color.link()))] {
            #expect(drawn.blueComponent > drawn.redComponent, "\(drawn)")
        }
        use(accent: "#ffee88")
        for drawn in [try ink(of: Button("More in the browser") {}.accentLink()), try ink(of: link.tint(Color.link()))] {
            #expect(drawn.redComponent > 0.9 && drawn.blueComponent < 0.8, "\(drawn)")
        }
    }
}
}
