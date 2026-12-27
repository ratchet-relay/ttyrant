import AppKit
import SwiftUI
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor struct ContextMeterTests {
    private static let size = CGSize(width: 220, height: 40)

    /// The meter as an agent's row shows it, on one of the row's backgrounds.
    private func meter(fill: Double, on background: some View, shades: ChromeShades) -> some View {
        ContextMeter(
            gauge: ClearMark.Gauge(fill: fill, mark: 0.6), threshold: "60% full",
            color: Color(nsColor: UsageColor.at(fill / 0.6, in: Appearance.defaultAgentUsageColors)),
            isLight: shades.isLight
        )
        .frame(width: Self.size.width - 20)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(background)
        .background(color(shades.bar))
    }

    private func color(_ rgb: RGB) -> Color { Color(nsColor: NSColor(hex: rgb.hex) ?? .black) }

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

    /// The mark once stretched the bar to 10 points.
    @Test func theBarIsSixPointsTallWithItsMark() throws {
        let shades = ChromeShades(background: try #require(RGB(hex: Theme.builtIns.flatMap { [$0.dark, $0.light] }[0].background)))
        let renderer = ImageRenderer(content: meter(fill: 0.25, on: Color.clear, shades: shades))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        func color(_ x: Int, _ y: Int) throws -> NSColor {
            try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }
        let behind = try color(2, 2)
        // Down the used part, the mark and the unused part.
        for x in [60, 260, 360] {
            #expect(try (0..<bitmap.pixelsHigh).filter { try contrast(color(x, $0), behind) > 1.05 }.count == 12)
        }
    }

    /// In the detail the bar stays in place from an agent that was compacted
    /// to one that was not. A row of the list has no empty line.
    @Test func theDetailKeepsTheRoomOfTheCompactedLine() throws {
        let store = AgentStore()
        store.apply(AgentEvent(paneID: "one", name: "SessionStart"))
        let model = AgentsPanelModel(store: store)
        let agent = try #require(store.roster["one"])
        func height(compactions: Int, keepsCountRoom: Bool) throws -> CGFloat {
            var meter = try #require(model.meter(agent, keepsCountRoom: keepsCountRoom))
            meter.compactions = compactions
            return NSHostingView(rootView: meter.frame(width: 200)).fittingSize.height
        }
        let compacted = try height(compactions: 1, keepsCountRoom: true)
        #expect(try height(compactions: 0, keepsCountRoom: true) == compacted)
        #expect(try height(compactions: 0, keepsCountRoom: false) == 6)
        #expect(compacted > 6)
    }

    @Test func theUnusedPartShowsToItsEndOnEveryThemeAndRow() throws {
        // The app's own colors stay as they are: every panel in the process
        // is drawn again when they change, under the tests that count that.
        for (theme, half) in Theme.builtIns.flatMap({ [($0, $0.dark), ($0, $0.light)] }) {
            let shades = ChromeShades(background: try #require(RGB(hex: half.panelBackground)))
            let rows: [(String, Color)] = [
                ("plain", .clear), ("hovered", color(shades.tab)),
                ("selected", Color.accentColor.opacity(0.35)),
            ]
            for (row, background) in rows {
                let renderer = ImageRenderer(content: meter(fill: 0.25, on: background, shades: shades))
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
