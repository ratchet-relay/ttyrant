import SwiftUI

/// Gives pickers, and AppKit's pop-up buttons, the look they have in System
/// Settings, in the room given: their arrows in a small bubble, and the whole button only under the pointer.
/// That look is had in a grouped form alone. The header of a section has it
/// without the card that rows come in. What the form keeps free around the
/// header reaches past that room, and is cut off.
struct FormLook<Content: View>: View {
    @ViewBuilder let content: Content
    /// Where the form puts its header. Measured, as it differs between versions of macOS.
    @State private var corner = CGPoint.zero
    /// More than a form keeps free on either side.
    private static var margin: CGFloat { 60 }

    var body: some View {
        GeometryReader { room in
            Form {
                Section {
                } header: {
                    content
                        .frame(width: room.size.width, height: room.size.height, alignment: .leading)
                        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .named("form")).origin } action: { corner = $0 }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            .frame(width: room.size.width + 2 * Self.margin, height: room.size.height + 2 * Self.margin)
            .coordinateSpace(.named("form"))
            .offset(x: -corner.x, y: -corner.y)
        }
        .clipped()
        .contentShape(Rectangle())
    }
}
