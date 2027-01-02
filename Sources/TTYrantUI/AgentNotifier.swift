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
    /// A request that is not shown whole, which can only be denied from here.
    private static let partCategory = "approval-part"
    /// The most characters of a request taken to show whole in a banner, when
    /// none is wider than a Latin one.
    nonisolated static let longestWhole = 80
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
            asking != nil ? (agent.reviewsPlan ? "Claude's plan is ready for review" : "Claude has a question") : agent.state == .blocked ? "Claude needs a permission" : "Claude finished"
        // Claude writes Markdown, which a notification cannot set: it gets
        // the text without it. A tool line is a command, and stays as it is.
        let body = asking.map(MarkdownBlock.plainText)
            ?? (agent.state == .blocked ? agent.toolLine : agent.lastMessage.map(MarkdownBlock.plainText))
        content.body = String((body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        content.userInfo = ["pane": agent.paneID]
        // One request can be answered from here, if all of it shows; with
        // several, the user should see which is which.
        if agent.approvals.count == 1, let approval = agent.approvals.first {
            let shown = Self.approvalText(approval)
            content.categoryIdentifier = shown.isWhole ? Self.approvalCategory : Self.partCategory
            content.userInfo["approval"] = approval.id
            content.body = shown.body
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
                intentIdentifiers: []),
            UNNotificationCategory(
                identifier: Self.partCategory,
                actions: [UNNotificationAction(identifier: "deny", title: "Deny")],
                intentIdentifiers: []),
        ])
    }

    /// A permission request as a notification shows it, and whether that is all of it.
    nonisolated static func approvalText(_ approval: Agent.Approval) -> (body: String, isWhole: Bool) {
        if let line = approval.wholeLine, line.count <= longestWhole,
            line.unicodeScalars.allSatisfy({ (" "..."~").contains($0) })
        {
            return (line, true)
        }
        return ("Click to see all of it before you allow it.\n" + approval.line.prefix(200), false)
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

    /// Posts what a program in a pane asked to show with OSC 9 or OSC 777.
    /// `open` is called with the pane id when it is clicked.
    func postProgram(title: String, body: String, tab: String, pane: String, open: @escaping (String) -> Void) {
        guard let center, let text = Self.programText(title: title, body: body, tab: tab) else { return }
        onOpen = open
        prepare(center)
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.body = text.body
        content.userInfo = ["pane": pane, "program": true]
        // One per pane, apart from its agent's: a later one replaces the earlier.
        let request = UNNotificationRequest(identifier: "\(pane).program", content: content, trigger: nil)
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    /// A program's notification as it is shown: control characters taken
    /// out, the tab's title when the program gave none, nothing when it is
    /// empty.
    nonisolated static func programText(title: String, body: String, tab: String) -> (title: String, body: String)? {
        func clean(_ text: String, limit: Int) -> String {
            let scalars = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            return String(String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces).prefix(limit))
        }
        let title = clean(title, limit: 100)
        let body = clean(body, limit: 300)
        guard !title.isEmpty || !body.isEmpty else { return nil }
        return (title.isEmpty ? clean(tab, limit: 100) : title, body)
    }

    /// Takes down the update's notification.
    func clearUpdate() {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.updateID])
    }

    /// Takes down a pane's notification: the user has looked at it.
    func clear(pane: String) {
        center?.removeDeliveredNotifications(withIdentifiers: [pane])
    }

    /// With the app in front, only a program's notification shows: it was
    /// posted for a pane the user is not looking at. The rest are posted
    /// only with the app in the background.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        notification.request.content.userInfo["program"] != nil ? [.banner, .list] : []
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
