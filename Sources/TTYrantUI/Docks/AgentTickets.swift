import SwiftUI
import TTYrantKit

/// The tickets read over the agents' details, in every window: each agent
/// has its own, so that one's ticket and comment are not another's.
@MainActor
final class AgentTickets {
    private let finder: TicketFinder
    /// By the agent's pane.
    private(set) var models: [String: TicketPageModel] = [:]
    private var fonts = (text: NSFont.systemFont(ofSize: 13), code: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
    var openInBrowser: (AgentTicket) -> Void = { $0.openInBrowser() }

    init(finder: TicketFinder) { self.finder = finder }

    /// Whether a ticket can be read here, now or once its plugin has started.
    func canRead(_ ticket: AgentTicket) -> Bool { finder.isAvailable || finder.isStarting(ticket.plugin) }

    func model(for pane: String) -> TicketPageModel {
        if let model = models[pane] { return model }
        let model = TicketPageModel(finder: finder)
        (model.font, model.codeFont) = fonts
        models[pane] = model
        return model
    }

    func page(_ ticket: AgentTicket, for pane: String) -> PanelPage {
        // The model is looked up each time: it may have been dropped since.
        PanelPage(id: ticket.id, title: { ticket.key }, onOpen: { self.model(for: pane).show(ticket) }) {
            TicketMark(mark: self.finder.mark(ticket.plugin), size: 16)
        } buttons: {
            TicketButtons(model: self.model(for: pane), ticket: ticket)
        } content: {
            TicketPageView(model: self.model(for: pane))
        }
    }

    func apply(_ appearance: Appearance) {
        fonts = (appearance.appFont, appearance.diffFont)
        for model in models.values { (model.font, model.codeFont) = fonts }
    }

    /// Those on screen read their tickets again, when they are among these; nil is any.
    func refreshShown(among ids: Set<AgentTicket.ID>?, at date: Date) {
        models.values.forEach { $0.refreshShown(among: ids, at: date) }
    }

    func pluginsReady() { models.values.forEach { $0.pluginsReady() } }

    /// Drops the tickets of agents that are gone, but none with a comment not sent.
    func keep(where isThere: (String) -> Bool) {
        models = models.filter { isThere($0.key) || $0.value.hasDraft }
    }
}
