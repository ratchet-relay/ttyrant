import Foundation

/// Everything the app can do, by name. Keybindings, menus and (later) the
/// extension API all refer to actions by these ids.
public enum ActionID: String, CaseIterable, Sendable {
    case newWindow = "window.new"
    case newTab = "tab.new"
    case nextTab = "tab.next"
    case previousTab = "tab.previous"
    case splitRight = "pane.splitRight"
    case splitDown = "pane.splitDown"
    case closePane = "pane.close"
    case focusNextPane = "pane.focusNext"
    case focusPreviousPane = "pane.focusPrevious"
    case clear = "terminal.clear"
    case copy = "terminal.copy"
    case paste = "terminal.paste"
    case selectAll = "terminal.selectAll"
    case openKeybindings = "app.openKeybindings"
    case quit = "app.quit"

    public var title: String {
        switch self {
        case .newWindow: "New Window"
        case .newTab: "New Tab"
        case .nextTab: "Show Next Tab"
        case .previousTab: "Show Previous Tab"
        case .splitRight: "Split Right"
        case .splitDown: "Split Down"
        case .closePane: "Close Pane"
        case .focusNextPane: "Select Next Pane"
        case .focusPreviousPane: "Select Previous Pane"
        case .clear: "Clear"
        case .copy: "Copy"
        case .paste: "Paste"
        case .selectAll: "Select All"
        case .openKeybindings: "Open Keybindings File"
        case .quit: "Quit TTYrant"
        }
    }

    public var defaultChord: String {
        switch self {
        case .newWindow: "cmd+n"
        case .newTab: "cmd+t"
        case .nextTab: "cmd+shift+]"
        case .previousTab: "cmd+shift+["
        case .splitRight: "cmd+d"
        case .splitDown: "cmd+shift+d"
        case .closePane: "cmd+w"
        case .focusNextPane: "cmd+]"
        case .focusPreviousPane: "cmd+["
        case .clear: "cmd+k"
        case .copy: "cmd+c"
        case .paste: "cmd+v"
        case .selectAll: "cmd+a"
        case .openKeybindings: "cmd+,"
        case .quit: "cmd+q"
        }
    }
}

public enum BindingTarget: Equatable, Sendable {
    case action(ActionID)
    case sendText(String)
}

/// The defaults with the user's file applied on top.
///
/// The file is a JSON object from chord to target:
/// `"cmd+k": "terminal.clear"` runs an action, `"cmd+shift+l": {"send": "ls -la\n"}`
/// types text into the focused pane, and `"cmd+w": null` removes a binding.
public struct Keybindings: Equatable, Sendable {
    public private(set) var bindings: [KeyChord: BindingTarget] = [:]
    /// Entries of the user's file that were skipped, in plain words.
    public private(set) var problems: [String] = []

    public init(userJSON: Data? = nil) {
        for action in ActionID.allCases {
            if let chord = KeyChord(action.defaultChord) {
                bindings[chord] = .action(action)
            }
        }
        guard let userJSON, !userJSON.isEmpty else { return }

        guard let object = try? JSONSerialization.jsonObject(with: userJSON) as? [String: Any] else {
            problems.append("The keybindings file is not a JSON object; using the defaults.")
            return
        }
        for (text, value) in object.sorted(by: { $0.key < $1.key }) {
            guard let chord = KeyChord(text) else {
                problems.append("\"\(text)\" is not a key combination.")
                continue
            }
            if value is NSNull {
                bindings[chord] = nil
            } else if let name = value as? String {
                if let action = ActionID(rawValue: name) {
                    bindings[chord] = .action(action)
                } else {
                    problems.append("\"\(text)\": there is no action named \"\(name)\".")
                }
            } else if let dictionary = value as? [String: Any], let send = dictionary["send"] as? String {
                bindings[chord] = .sendText(send)
            } else {
                problems.append("\"\(text)\": expected an action name, {\"send\": \"text\"} or null.")
            }
        }
    }

    /// The chord shown beside an action in the menus. With several, the shortest wins.
    public func chord(for action: ActionID) -> KeyChord? {
        bindings
            .filter { $0.value == .action(action) }
            .map(\.key)
            .min { ($0.description.count, $0.description) < ($1.description.count, $1.description) }
    }
}
