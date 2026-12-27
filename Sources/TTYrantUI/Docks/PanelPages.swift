import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// A page in the viewer, such as a ticket or a file's diff. The viewer draws
/// its header; what is in it is the page's own.
struct PanelPage: Hashable {
    /// Which page it is, among all there are.
    let id: AnyHashable
    /// These are asked each time the page is drawn, so that it follows what they read.
    let title: @MainActor () -> String
    /// For the title, when it does not say everything.
    let help: String?
    let icon: @MainActor () -> AnyView
    /// Its own buttons, between its title and Close.
    let buttons: @MainActor () -> AnyView
    let content: @MainActor () -> AnyView
    /// Called each time the page is opened, also by going back or forward to it.
    let onOpen: @MainActor () -> Void
    /// Whether there is still something to show. Back and Forward pass over it when not.
    let isThere: @MainActor () -> Bool

    init(
        id: AnyHashable, title: @escaping @MainActor () -> String, help: String? = nil,
        isThere: @escaping @MainActor () -> Bool = { true }, onOpen: @escaping @MainActor () -> Void = {},
        @ViewBuilder icon: @escaping @MainActor () -> some View, @ViewBuilder buttons: @escaping @MainActor () -> some View,
        @ViewBuilder content: @escaping @MainActor () -> some View
    ) {
        self.id = id
        self.title = title
        self.help = help
        self.isThere = isThere
        self.onOpen = onOpen
        self.icon = { AnyView(icon()) }
        self.buttons = { AnyView(buttons()) }
        self.content = { AnyView(content()) }
    }

    static func == (a: PanelPage, b: PanelPage) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The pages open in a window's viewer: one for each subject, which is the
/// pane of a tab's agent, and only the page of the one on show is seen.
@MainActor
@Observable
final class PanelPages: HistoryPanel {
    /// What the viewer shows for a subject; without a page, it is not there.
    struct Place: Hashable {
        var subject: String
        var page: PanelPage?
    }

    var font = NSFont.systemFont(ofSize: 13)
    private var open: [String: PanelPage] = [:]
    /// What the tab on show is about. Read from observable state, so that a change is noticed.
    @ObservationIgnored var subject: () -> String? = { nil }
    /// Called with where a move the user made was from, and where it went.
    @ObservationIgnored var onMove: (Place, Place) -> Void = { _, _ in }
    /// Called when what is in the viewer has changed under the user: a page
    /// opened or closed, or went with its subject.
    @ObservationIgnored var onChange: () -> Void = {}

    /// The page in the viewer now.
    var shown: PanelPage? { subject().flatMap { open[$0] } }

    func page(over subject: String) -> PanelPage? { open[subject] }

    /// Opens a page over a subject in place of the one it has, or closes that with nil.
    func show(_ page: PanelPage?, over subject: String) {
        let from = Place(subject: subject, page: open[subject])
        let to = Place(subject: subject, page: page)
        put(to)
        if from != to { onMove(from, to) }
    }

    /// Closes the page on show, and moves nothing else.
    func close() {
        if let subject = subject() { show(nil, over: subject) }
    }

    /// Takes away a subject's page, for `put` in another window. This is no move.
    func take(from subject: String) -> PanelPage? { open.removeValue(forKey: subject) }

    /// Puts a page where it was before, or closes one. This is no move.
    func put(_ place: Place) {
        guard place.page != nil || open[place.subject] != nil else { return }
        open[place.subject] = place.page
        place.page?.onOpen()
        // The keyboard may be in the page of another subject, which stays.
        if place.subject == subject() { onChange() }
    }

    /// Puts back a page that was open when the app quit. It is not opened:
    /// what it shows is its own to read, once it is on screen. This is no move.
    func restore(_ page: PanelPage, over subject: String) {
        open[subject] = page
        if subject == self.subject() { onChange() }
    }

    /// Drops the pages that are gone. The tab on show may be another by now,
    /// so it is the view that says when a page has gone.
    func keep(where isThere: (String, PanelPage) -> Bool) {
        open.filter { !isThere($0.key, $0.value) }.keys.forEach { open[$0] = nil }
    }

    // MARK: History

    func isAt(_ place: AnyHashable) -> Bool {
        guard let place = place.base as? Place else { return false }
        return place.subject == subject() && place.page == open[place.subject]
    }

    func go(to place: AnyHashable) -> PanelStep {
        guard let place = place.base as? Place else { return .gone }
        guard place.subject == subject() else { return .notOnShow }
        if let page = place.page, !page.isThere() { return .gone }
        put(place)
        return .went
    }
}

/// The viewer: a panel with no button of its own, on show only while a page
/// is open in it. It lies over whatever is in its slot, which is there again
/// once the page is closed.
struct ViewerView: View {
    let pages: PanelPages

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ pages: PanelPages) -> NSView {
        let view = NSHostingView(rootView: ViewerView(pages: pages))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(pages.font as CTFont) }

    var body: some View {
        let page = pages.shown
        let place = page.map { PanelPages.Place(subject: pages.subject() ?? "", page: $0) }
        ZStack {
            if let page {
                VStack(spacing: 0) {
                    header(page)
                    page.content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .font(font)
                // Another subject may have the same page open, with a state of its own.
                .id(place)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .onChange(of: place) { old, _ in if old != nil { pages.onChange() } }
    }

    private func header(_ page: PanelPage) -> some View {
        HStack(spacing: 6) {
            page.icon().foregroundStyle(Color.part(.text))
            Text(page.title())
                .font(font.weight(.semibold))
                .foregroundStyle(Color.part(.text))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .help(page.help ?? "")
            Spacer(minLength: 4)
            page.buttons()
            IconButton(icon: .dismiss, help: "Close", action: pages.close)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 40)
    }
}
