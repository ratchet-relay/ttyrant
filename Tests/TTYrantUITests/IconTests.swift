import AppKit
import DatabaseDriver
import Foundation
import MySQLDriver
import PostgresDriver
import SQLServerDriver
import Testing
@testable import TTYrantUI

@MainActor @Suite struct IconTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Every source file of the app, by name.
    private static func sources() throws -> [(file: String, text: String)] {
        let files = try #require(FileManager.default.enumerator(
            at: root.appendingPathComponent("Sources"), includingPropertiesForKeys: nil))
        return try files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    @Test func everyIconDrawsInItsColor() throws {
        for icon in Icon.allCases {
            let image = icon.image(size: 16, color: .red)
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 32, height: 32))
            NSGraphicsContext.restoreGraphicsState()
            var inked = 0, clear = 0
            for x in 0..<32 {
                for y in 0..<32 {
                    guard let color = rep.colorAt(x: x, y: y) else { continue }
                    if color.alphaComponent < 0.05 { clear += 1 }
                    if color.alphaComponent > 0.5, color.redComponent > 0.8, color.blueComponent < 0.3 { inked += 1 }
                }
            }
            #expect(inked > 10 && clear > 10, "\(icon): \(inked) inked, \(clear) clear")
        }
    }

    @Test func aSmallIconUsesTheDrawingMadeForItsSize() {
        #expect(Icon.add.url(size: 12)?.lastPathComponent == "plus_16_line.svg")
        #expect(Icon.add.url(size: 16)?.lastPathComponent == "plus_16_line.svg")
        #expect(Icon.add.url(size: 20)?.lastPathComponent == "plus_20_line.svg")
        #expect(Icon.add.url(size: 32)?.lastPathComponent == "plus_20_line.svg")
        // One that names its drawing uses it at every size.
        #expect(Icon.table.url(size: 16)?.lastPathComponent == "table_24_line.svg")
        #expect(Icon.table.url(size: 20)?.lastPathComponent == "table_24_line.svg")
    }

    @Test func aConnectionShowsItsDatabasesLogo() {
        #expect(Icon.driver(MySQLDriver().id) == .mysql)
        #expect(Icon.driver(PostgresDriver().id) == .postgresql)
        #expect(Icon.driver(SQLServerDriver().id) == .databaseFilled)
        #expect(Icon.driver("oracle") == .plug)
    }

    @Test func aTemplateKeepsItsSizeAndDescription() {
        let image = Icon.add.image(size: 14, description: "New Tab")
        #expect(image.isTemplate && image.size == NSSize(width: 14, height: 14))
        #expect(image.accessibilityDescription == "New Tab")
        #expect(Icon.add.image(size: 14).accessibilityDescription == nil)
    }

    /// Layout files hold these names: one that changes loses the user's icon.
    @Test func workspaceIconsKeepTheirNamesInLayoutFiles() {
        #expect(WorkspacesPanelModel.symbols.map(\.name) == [
            "terminal.fill", "hammer.fill", "wrench.and.screwdriver.fill", "server.rack", "cylinder.split.1x2.fill",
            "globe", "doc.text.fill", "flask.fill", "ant.fill", "bolt.fill", "leaf.fill", "flame.fill", "star.fill",
            "book.fill", "cloud.fill", "cpu.fill", "lock.fill", "chart.bar.fill",
        ])
        #expect(WorkspacesPanelModel.icon(named: "hammer.fill") == .hammer)
        #expect(WorkspacesPanelModel.icon(named: "no.such.icon") == nil)
        #expect(WorkspacesPanelModel.icon(named: nil) == nil)
    }

    /// AppKit shows a tooltip from a tracking area of its own, which a view
    /// that replaces every area it has would drop.
    @Test func trackingThePointerKeepsTheTooltip() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let button = ToolbarButton(icon: .export, help: "Export Results…")
        button.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        window.contentView?.addSubview(button)
        for _ in 0..<3 { button.updateTrackingAreas() }
        #expect(button.toolTip == "Export Results…")
        #expect(button.trackingAreas.filter { $0.owner === button }.count == 1)
        #expect(button.trackingAreas.contains { $0.owner !== button }, "the tooltip's area is gone")
    }

    @Test func noViewDropsTrackingAreasItDidNotMake() throws {
        for (file, text) in try Self.sources() where file != "HoverTracking.swift" {
            #expect(!text.contains("removeTrackingArea"), "\(file): use trackHover, which keeps the tooltip")
        }
    }

    @Test func aCatalogIconSaysWhatItIs() {
        #expect(CatalogIcon.meaning(CatalogNode(name: "v", kind: "materialized view")) == "Materialized view")
        #expect(CatalogIcon.meaning(CatalogNode(name: "id", kind: "column", detail: "uuid")) == "Identifier column")
        #expect(CatalogIcon.meaning(CatalogNode(name: "n", kind: "column", detail: "integer")) == "Number column")
    }

    @Test func noViewDrawsAnSFSymbol() throws {
        for (file, text) in try Self.sources() {
            for call in ["systemSymbolName:", "systemName:", "systemImage:"] {
                #expect(!text.contains(call), "\(file) uses \(call)")
            }
        }
    }
}
