import SwiftUI
import TTYrantKit

/// The tickets read over the agents' details, in every window. A ticket read
/// for two agents is two of these, so that one's comment is not the other's.
@MainActor
final class AgentTickets {
    private struct Key: Hashable {
        /// The agent's.
        var pane: String
        var ticket: AgentTicket.ID
    }

    private let finder: TicketFinder
    private var models: [Key: TicketPageModel] = [:]
    private var fonts = (text: NSFont.systemFont(ofSize: 13), code: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
    var openInBrowser: (AgentTicket) -> Void = { $0.openInBrowser() }

    init(finder: TicketFinder) { self.finder = finder }

    /// How many tickets are kept, open or not.
    var count: Int { models.count }

    /// Whether a ticket can be read here, now or once its plugin has started.
    func canRead(_ ticket: AgentTicket) -> Bool { finder.isAvailable || finder.isStarting(ticket.plugin) }

    func model(_ ticket: AgentTicket, for pane: String) -> TicketPageModel {
        let key = Key(pane: pane, ticket: ticket.id)
        if let model = models[key] { return model }
        let model = TicketPageModel(finder: finder)
        (model.font, model.codeFont) = fonts
        models[key] = model
        return model
    }

    func page(_ ticket: AgentTicket, for pane: String) -> PanelPage {
        // The model is looked up each time: it may have been dropped since.
        PanelPage(id: ticket.id, title: { ticket.key }, onOpen: { self.model(ticket, for: pane).show(ticket) }) {
            TicketMark(mark: self.finder.mark(ticket.plugin), size: 16)
        } buttons: {
            TicketButtons(model: self.model(ticket, for: pane), ticket: ticket)
        } content: {
            TicketPageView(model: self.model(ticket, for: pane))
        }
    }

    /// The ticket a page of a pane's agent shows, as it was last read, to be saved.
    func ticket(on page: PanelPage?, for pane: String) -> AgentTicket? {
        guard let id = page?.id.base as? AgentTicket.ID else { return nil }
        return models[Key(pane: pane, ticket: id)]?.shown?.listed
    }

    /// The page of a ticket that was open when the app quit, with what was
    /// saved of it. It is read once it is on screen, so that one out of sight
    /// starts no plugin.
    func restore(_ ticket: AgentTicket, for pane: String) -> PanelPage {
        model(ticket, for: pane).restore(ticket)
        return page(ticket, for: pane)
    }

    func apply(_ appearance: Appearance) {
        fonts = (appearance.appFont, appearance.diffFont)
        for model in models.values { (model.font, model.codeFont) = fonts }
    }

    /// Those on screen are read again, when they are among these; nil is any.
    func refreshShown(among ids: Set<AgentTicket.ID>?, at date: Date) {
        models.values.forEach { $0.refreshShown(among: ids, at: date) }
    }

    func pluginsReady() { models.values.forEach { $0.pluginsReady() } }

    /// Drops the tickets of agents that are gone, but none with a comment not sent.
    func keep(where isThere: (String) -> Bool) {
        models = models.filter { isThere($0.key.pane) || !$0.value.draft.isEmpty }
    }
}
