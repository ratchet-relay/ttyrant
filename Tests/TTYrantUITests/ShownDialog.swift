import AppKit
import SwiftUI
@testable import TTYrantUI

extension NSWindow {
    /// What a `DialogSheet` shows in the window, when it is of this type.
    func shownDialog<Content: View>(_ type: Content.Type) -> Content? {
        (contentViewController as? NSHostingController<ModifiedContent<Content, ThemedDialog>>)?.rootView.content
    }
}
