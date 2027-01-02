import AppKit
import SwiftUI

/// The row at the top of a panel: its title, its buttons and one that hides
/// it. Under a tab of the bottom dock only the panel's own buttons are left,
/// as the title is on the tab and the dock has a button that hides it.
struct PanelHeader<Buttons: View>: View {
    let title: String
    let font: NSFont
    let hasTab: Bool
    let onHide: () -> Void
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack {
            if !hasTab {
                Text(title)
                    .font(Font(font as CTFont).weight(.semibold))
                    .foregroundStyle(Color.part(.text))
            }
            Spacer()
            buttons
            if !hasTab { IconButton(icon: .subtract, help: "Hide", action: onHide) }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: hasTab ? 28 : 40)
    }
}
