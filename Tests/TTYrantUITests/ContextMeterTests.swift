import AppKit
import SwiftUI
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor struct ContextMeterTests {
    private static let size = CGSize(width: 220, height: 40)

    /// The meter as an agent's row shows it, on one of the row's backgrounds.
    private func meter(fill: Double, on background: some View) -> some View {
        ContextMeter(
            gauge: ClearMark.Gauge(fill: fill, mark: 0.6), label: "Clear at 60%",
            color: Color(nsColor: UsageColor.at(fill / 0.6, in: Appearance.defaultAgentUsageColors))
        )
        .frame(width: Self.size.width - 20)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(background)
        .background(Color(nsColor: ChromeColors.shared.bar))
    }

    private func luminance(_ color: NSColor) -> Double {
        func linear(_ value: CGFloat) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    /// The contrast of two colors, from 1 (none) to 21.
    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let (a, b) = (luminance(a), luminance(b))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @Test func theUnusedPartShowsToItsEndOnEveryThemeAndRow() throws {
        defer { ChromeColors.shared.follow(Appearance()) }

        for theme in Theme.all {
            var appearance = Appearance()
            appearance.themeID = theme.id
            ChromeColors.shared.follow(appearance)
            let rows: [(String, Color)] = [
                ("plain", .clear), ("hovered", Color(nsColor: ChromeColors.shared.tab)),
                ("selected", Color.accentColor.opacity(0.35)),
            ]
            for (row, background) in rows {
                let renderer = ImageRenderer(content: meter(fill: 0.25, on: background))
                renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
                func color(_ x: Int, _ y: Int) throws -> NSColor {
                    try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                }
                let behind = try color(2, 2)
                // The bar's rows, found down a column of its unused part.
                let bar = try (0..<bitmap.pixelsHigh).filter { try contrast(color(360, $0), behind) > 1.05 }
                let middle = try (#require(bar.first) + #require(bar.last)) / 2
                // The last of the room it is given, in line with what is around it.
                let end = try (416..<bitmap.pixelsWide).map { try contrast(color($0, middle), behind) }.max() ?? 1
                #expect(end > 2.5, "\(theme.id), \(row): the right end does not show")

                let track = try color(360, middle)
                let used = try (100..<130).map { try contrast(color($0, middle), track) }.max() ?? 1
                #expect(used > 2.5, "\(theme.id), \(row): the used part blends in")
                #expect(try contrast(color(260, middle), track) > 2.5, "\(theme.id), \(row): the mark blends in")
            }
        }
    }
}
