import AppKit
import TTYrantKit
@preconcurrency import UserNotifications

/// Posts a system notification for an agent that needs the user. Only an
/// app with a bundle may: a development build run from the command line
/// has none, and there this does nothing.
@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()

    private var onOpen: ((String) -> Void)?
    private var isReady = false

    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    /// `open` is called with the agent's pane id when its notification is clicked.
    func post(_ agent: Agent, open: @escaping (String) -> Void) {
        guard let center else { return }
        onOpen = open
        if !isReady {
            isReady = true
            center.delegate = self
        }
        let content = UNMutableNotificationContent()
        content.title = agent.title
        content.subtitle = agent.state == .blocked ? "Claude needs a permission" : "Claude is waiting on you"
        let body = agent.state == .blocked ? agent.toolLine : agent.lastMessage
        content.body = String((body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        content.userInfo = ["pane": agent.paneID]
        // One per pane: a later one replaces the earlier.
        let request = UNNotificationRequest(identifier: agent.paneID, content: content, trigger: nil)
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    /// Takes down a pane's notification: the user has looked at it.
    func clear(pane: String) {
        center?.removeDeliveredNotifications(withIdentifiers: [pane])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let pane = response.notification.request.content.userInfo["pane"] as? String
        await MainActor.run {
            if let pane { self.onOpen?(pane) }
        }
    }
}
