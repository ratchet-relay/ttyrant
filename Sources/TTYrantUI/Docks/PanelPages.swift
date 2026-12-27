import Observation
import SwiftUI
import TTYrantKit

/// A page that covers a panel until it is closed, such as a ticket over an
/// agent. The panel draws its header; what is in it is the page's own.
struct PanelPage: Hashable {
    /// Which page it is, among those of its panel.
    let id: AnyHashable
    /// These are asked each time the page is drawn, so that it follows what they read.
    let title: @MainActor () -> String
    /// For the title, when it does not say everything.
    let help: String?
    let icon: @MainActor () -> AnyView
    /// Its own buttons, between its title and Hide.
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

/// The pages open over a panel: one for each subject the panel can be about,
/// such as an agent, and only the page of the one on show is seen.
@MainActor
@Observable
final class PanelPages: HistoryPanel {
    /// What covers the panel for a subject; without a page, nothing does.
    struct Place: Hashable {
        var subject: String
        var page: PanelPage?
    }

    private var open: [String: PanelPage] = [:]
    /// What the panel is about now. Read from observable state, so that a change is noticed.
    @ObservationIgnored var subject: () -> String? = { nil }
    /// Called with where a move the user made was from, and where it went.
    @ObservationIgnored var onMove: (Place, Place) -> Void = { _, _ in }
    /// Called when what covers the panel has changed under the user: a page
    /// opened or closed, or went with its subject.
    @ObservationIgnored var onChange: () -> Void = {}

    /// The page over the panel now.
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

    /// Drops the pages of subjects that are gone. The panel may be about
    /// another one by now, so it is its view that says when a page has gone.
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

/// A panel with the page that covers it, if any. Covered, the panel stays as
/// it is, so that its scroll position and folds are there again after Back.
struct PagedPanel<Panel: View>: View {
    let pages: PanelPages
    let font: Font
    let onHide: () -> Void
    @ViewBuilder let panel: Panel

    var body: some View {
        let page = pages.shown
        let place = page.map { PanelPages.Place(subject: pages.subject() ?? "", page: $0) }
        ZStack {
            // Not under an opaque page: the docks can be see-through.
            panel
                .opacity(page == nil ? 1 : 0)
                .disabled(page != nil)
                .allowsHitTesting(page == nil)
                .accessibilityHidden(page != nil)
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
        .onChange(of: place) { old, _ in if old != nil { pages.onChange() } }
    }

    private func header(_ page: PanelPage) -> some View {
        HStack(spacing: 6) {
            IconButton(icon: .chevronLeft, help: "Back", action: pages.close)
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
            IconButton(icon: .subtract, help: "Hide", action: onHide)
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
    }
}
