import AppKit
import SwiftUI
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct ReviewKeysTests {
    /// The list has 12 points on each side, 48 for a key and 8 after it.
    @Test func everyTextFitsAtEverySizeOfTheAppFont() {
        for size in stride(from: Appearance.appFontSizeRange.lowerBound, through: Appearance.appFontSizeRange.upperBound, by: 1) {
            let font = NSFont.systemFont(ofSize: size)
            let room = ReviewKeys.width(font: font) - 80
            for action in ReviewKeys.Action.allCases {
                let text = NSHostingView(rootView: Text(action.rawValue).font(Font(font as CTFont)).lineLimit(1).fixedSize())
                #expect(text.fittingSize.width <= room, "\(action.rawValue) at \(size) points")
            }
        }
    }
}
