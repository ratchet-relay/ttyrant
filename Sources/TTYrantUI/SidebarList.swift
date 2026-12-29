import SwiftUI

/// A page a sidebar lists, as in Settings and the connection dialog.
protocol SidebarItem: Hashable, Identifiable {
    var title: String { get }
    var icon: Icon { get }
    var color: Color { get }
}

extension SidebarItem {
    /// The page `offset` places down `items`, stopping at either end.
    func stepped(by offset: Int, in items: [Self]) -> Self {
        guard let index = items.firstIndex(of: self) else { return self }
        return items[min(max(index + offset, 0), items.count - 1)]
    }
}

extension SidebarItem where Self: CaseIterable {
    func stepped(by offset: Int) -> Self { stepped(by: offset, in: Array(Self.allCases)) }
}

/// The rounded colored tile System Settings puts beside each section.
struct SidebarTile: View {
    let icon: Icon
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                IconView(icon, size: (size * 0.64).rounded())
                    .foregroundStyle(.white)
            }
    }
}

/// What a sidebar says about a page, after its name.
enum SidebarBadge {
    /// It is turned on.
    case on
    /// A field on it needs attention.
    case problem
}

/// The pages, one under the other, with the one on show filled in.
struct SidebarList<Item: SidebarItem>: View {
    let items: [Item]
    @Binding var selection: Item
    /// Whether it has the keyboard when it appears.
    var takesFocus = false
    var badge: (Item) -> SidebarBadge? = { _ in nil }

    @Environment(\.textOverSelection) private var textOverSelection
    @FocusState private var hasFocus: Bool

    var body: some View {
        VStack(spacing: 2) {
            ForEach(items) { item in
                let selected = item == selection
                Button {
                    selection = item
                    hasFocus = true
                } label: {
                    HStack(spacing: 8) {
                        SidebarTile(icon: item.icon, color: item.color)
                        Text(item.title).lineLimit(1)
                        Spacer(minLength: 0)
                        switch badge(item) {
                        case .on:
                            Text("On").font(.callout).opacity(0.7)
                        case .problem:
                            IconView(.error, size: 14)
                                .foregroundStyle(selected ? textOverSelection : Color.red)
                                .accessibilityLabel("Needs attention")
                        case nil:
                            EmptyView()
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 32)
                    .foregroundStyle(selected ? AnyShapeStyle(textOverSelection) : AnyShapeStyle(.primary))
                    .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        // The list takes the keys, not each row, so the arrows step
        // through the pages the way System Settings does.
        .focusable()
        .focused($hasFocus)
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { step(-1) }
        .onKeyPress(.downArrow) { step(1) }
        .onAppear { if takesFocus { hasFocus = true } }
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        selection = selection.stepped(by: offset, in: items)
        return .handled
    }
}

extension View {
    /// Puts a sidebar on the panel that floats at the left of its window, as
    /// tall as that is. `width` is with the space around the panel.
    func sidebarPanel(width: CGFloat) -> some View {
        let inset: CGFloat = 8
        return frame(width: width - inset)
            .modifier(PanelBackground())
            .padding([.leading, .vertical], inset)
    }
}

private struct PanelBackground: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}
