import AppKit
import TTYrantKit
@preconcurrency import UserNotifications

/// Posts a system notification for an agent that needs the user, or for a
/// new version of the app. Only an
/// app with a bundle may: a development build run from the command line
/// has none, and there this does nothing.
@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()

    private var onOpen: ((String) -> Void)?
    private var onAnswer: ((String, Bool) -> Void)?
    private var onUpdate: (() -> Void)?
    private static let updateID = "update"
    private static let approvalCategory = "approval"
    private var isReady = false

    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    /// `open` is called with the agent's pane id when its notification is clicked.
    /// `answer` is called with a permission request's id and the user's
    /// yes or no, when they answer from the notification.
    func post(_ agent: Agent, open: @escaping (String) -> Void, answer: @escaping (String, Bool) -> Void) {
        guard let center else { return }
        onOpen = open
        onAnswer = answer
        prepare(center)
        let content = UNMutableNotificationContent()
        content.title = agent.title
        let asking = agent.state == .blocked && agent.approvals.isEmpty ? agent.question : nil
        content.subtitle =
            asking != nil ? (agent.reviewsPlan ? "Claude's plan is ready for review" : "Claude has a question") : agent.state == .blocked ? "Claude needs a permission" : "Claude finished — your turn"
        // Claude writes Markdown, which a notification cannot set: it gets
        // the text without it. A tool line is a command, and stays as it is.
        let body = asking.map(MarkdownBlock.plainText)
            ?? (agent.state == .blocked ? agent.toolLine : agent.lastMessage.map(MarkdownBlock.plainText))
        content.body = String((body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        content.userInfo = ["pane": agent.paneID]
        // One request can be answered from here; with several, the user
        // should see which is which.
        if agent.approvals.count == 1, let approval = agent.approvals.first {
            content.categoryIdentifier = Self.approvalCategory
            content.userInfo["approval"] = approval.id
            content.body = String(approval.line.prefix(300))
        }
        // One per pane: a later one replaces the earlier.
        let request = UNNotificationRequest(identifier: agent.paneID, content: content, trigger: nil)
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    private func prepare(_ center: UNUserNotificationCenter) {
        guard !isReady else { return }
        isReady = true
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.approvalCategory,
                actions: [
                    UNNotificationAction(identifier: "allow", title: "Allow"),
                    UNNotificationAction(identifier: "deny", title: "Deny"),
                ],
                intentIdentifiers: [])
        ])
    }

    /// Says a new version of TTYrant is ready; `open` is called when it is clicked.
    func postUpdate(version: String, open: @escaping () -> Void) {
        guard let center else { return }
        onUpdate = open
        prepare(center)
        let content = UNMutableNotificationContent()
        content.title = "TTYrant \(version) is available"
        content.body = "Click to see what changed and install it."
        content.userInfo = ["update": version]
        let request = UNNotificationRequest(identifier: Self.updateID, content: content, trigger: nil)
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    /// Takes down the update's notification.
    func clearUpdate() {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.updateID])
    }

    /// Takes down a pane's notification: the user has looked at it.
    func clear(pane: String) {
        center?.removeDeliveredNotifications(withIdentifiers: [pane])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        let pane = info["pane"] as? String
        let approval = info["approval"] as? String
        let action = response.actionIdentifier
        let update = info["update"] != nil
        await MainActor.run {
            if update {
                self.onUpdate?()
            } else if let approval, action == "allow" || action == "deny" {
                self.onAnswer?(approval, action == "allow")
            } else if let pane {
                self.onOpen?(pane)
            }
        }
    }
}
