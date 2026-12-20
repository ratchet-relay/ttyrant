import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Workspaces panel shows and what it asks for. The window
/// controller fills it from the layout and does the work.
@MainActor
@Observable
final class WorkspacesPanelModel {
    struct Item: Identifiable, Equatable {
        let id: WorkspaceID
        var title: String
        var tabCount: Int
        /// How an agent in one of its panes calls for the user, the most
        /// urgent if several do.
        var attention: Attention?
    }

    var items: [Item] = []
    var selected: WorkspaceID?
    /// The workspace whose title is being typed, if any.
    var editing: WorkspaceID?
    var font = NSFont.systemFont(ofSize: 13)

    @ObservationIgnored var onSelect: (WorkspaceID) -> Void = { _ in }
    @ObservationIgnored var onRename: (WorkspaceID, String) -> Void = { _, _ in }
    @ObservationIgnored var onClose: (WorkspaceID) -> Void = { _ in }
    @ObservationIgnored var onNew: () -> Void = {}
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}
    /// Called when a title field lets go of the keyboard.
    @ObservationIgnored var onEndEditing: () -> Void = {}

    func finishEditing(_ id: WorkspaceID, title: String?) {
        guard editing == id else { return }
        editing = nil
        if let title { onRename(id, title) }
        onEndEditing()
    }
}

/// The list of a window's workspaces. A click shows a workspace's tabs, a
/// double click renames it.
struct WorkspacesPanelView: View {
    let model: WorkspacesPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: WorkspacesPanelModel) -> NSView {
        let view = NSHostingView(rootView: WorkspacesPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Workspaces")
                    .font(Font(model.font as CTFont).weight(.semibold))
                    .foregroundStyle(Color.ink(0.88))
                Spacer()
                PanelHeaderButton(symbol: "plus", help: "New Workspace", action: model.onNew)
                PanelHeaderButton(symbol: "minus", help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.items) { item in
                        WorkspaceRow(model: model, item: item)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }
}

private struct WorkspaceRow: View {
    let model: WorkspacesPanelModel
    let item: WorkspacesPanelModel.Item
    @State private var isHovered = false
    @State private var draft = ""
    @FocusState private var fieldHasFocus: Bool

    private var isSelected: Bool { model.selected == item.id }
    private var isEditing: Bool { model.editing == item.id }

    var body: some View {
        HStack(spacing: 6) {
            if isEditing {
                TextField("Title", text: $draft)
                    .textFieldStyle(.plain)
                    .focused($fieldHasFocus)
                    .onSubmit { model.finishEditing(item.id, title: draft) }
                    .onExitCommand { model.finishEditing(item.id, title: nil) }
                    .onAppear {
                        draft = item.title
                        fieldHasFocus = true
                    }
                    .onChange(of: fieldHasFocus) { _, focused in
                        if !focused { model.finishEditing(item.id, title: draft) }
                    }
            } else {
                Text(item.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let attention = item.attention {
                    Circle()
                        .fill(Color(nsColor: attention.color))
                        .frame(width: 7, height: 7)
                        .help("An agent here needs you")
                }
                Text("\(item.tabCount)")
                    .monospacedDigit()
                    .foregroundStyle(Color.ink(0.5))
                    .help(item.tabCount == 1 ? "1 tab" : "\(item.tabCount) tabs")
            }
        }
        .font(Font(model.font as CTFont))
        .foregroundStyle(Color.ink(isSelected ? 0.95 : 0.78))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isSelected
                        ? Color.accentColor.opacity(0.35)
                        : Color(nsColor: isHovered ? ChromeColors.shared.tab : .clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { if !isEditing { model.onSelect(item.id) } }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.editing = item.id })
        .contextMenu {
            Button("Rename") { model.editing = item.id }
            Button("Close Workspace") { model.onClose(item.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
