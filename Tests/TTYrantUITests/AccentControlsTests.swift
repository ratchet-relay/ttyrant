import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

extension SharedThemeTests {
@MainActor
@Suite(.serialized) struct AccentControlsTests {
    /// The color most of what the view draws is in: its text, since a button's
    /// fill is not drawn in a window that was never on screen.
    private func ink(of root: some View) throws -> NSColor {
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
        let most = try #require(counts.max { $0.value < $1.value }?.key).map { CGFloat($0) / 15 }
        return NSColor(srgbRed: most[0], green: most[1], blue: most[2], alpha: 1)
    }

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
        use(accent: nil)
        #expect(try ink(of: ReviewButton(reviewed: false) {}).greenComponent > 0.9)
        // A pale accent, as Catppuccin's: white would not read on it.
        use(accent: "#ffee88")
        #expect(try ink(of: ReviewButton(reviewed: false) {}).greenComponent < 0.1)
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
