import AppKit
import Testing
@testable import TTYrantUI

@MainActor struct GridHeaderCellTests {
    /// AppKit copies cells with NSCopyObject; a copy drawn after the
    /// original is gone must not reach for anything the original owned.
    @Test func aCopyDrawsAfterTheOriginalIsGone() throws {
        var copies: [NSCell] = []
        for index in 0..<200 {
            let cell = GridHeaderCell(textCell: "column \(index)")
            cell.font = GridHeaderCell.font(for: NSFont(name: "Menlo", size: CGFloat(10 + index % 7)) ?? .systemFont(ofSize: 12))
            cell.textColor = NSColor(calibratedRed: CGFloat(index) / 200, green: 0.5, blue: 0.5, alpha: 1)
            copies.append(try #require(cell.copy() as? NSCell))
        }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        let image = NSImage(size: view.frame.size)
        image.lockFocus()
        for copy in copies {
            copy.draw(withFrame: view.bounds, in: view)
            #expect((copy as? GridHeaderCell)?.font?.fontName.hasPrefix("Menlo") == true)
        }
        image.unlockFocus()
    }
}
