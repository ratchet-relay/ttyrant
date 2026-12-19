import Foundation

/// A key plus modifiers, written as text such as `cmd+shift+d`.
public struct KeyChord: Hashable, Sendable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let control = Modifiers(rawValue: 1)
        public static let option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)
    }

    public static let namedKeys: Set<String> = [
        "enter", "tab", "space", "escape", "delete", "up", "down", "left", "right",
    ]

    private static let modifierNames: [String: Modifiers] = [
        "ctrl": .control, "control": .control,
        "opt": .option, "option": .option, "alt": .option,
        "shift": .shift,
        "cmd": .command, "command": .command,
    ]

    private static let keyAliases = ["return": "enter", "esc": "escape", "backspace": "delete"]

    public let modifiers: Modifiers
    /// One lowercase character, a name from `namedKeys`, or `f1` through `f20`.
    public let key: String

    public init?(modifiers: Modifiers, key: String) {
        let lowered = key.lowercased()
        let resolved = Self.keyAliases[lowered] ?? lowered
        guard resolved.count == 1 || Self.namedKeys.contains(resolved) || Self.functionKeyNumber(resolved) != nil else {
            return nil
        }
        self.modifiers = modifiers
        self.key = resolved
    }

    public init?(_ text: String) {
        var rest = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !rest.isEmpty else { return nil }

        let keyPart: String
        if rest == "+" {
            keyPart = "+"
            rest = ""
        } else if rest.hasSuffix("++") {
            keyPart = "+"
            rest = String(rest.dropLast(2))
        } else if let plus = rest.lastIndex(of: "+") {
            keyPart = String(rest[rest.index(after: plus)...])
            rest = String(rest[..<plus])
        } else {
            keyPart = rest
            rest = ""
        }

        var modifiers: Modifiers = []
        if !rest.isEmpty {
            for name in rest.split(separator: "+", omittingEmptySubsequences: false) {
                guard let modifier = Self.modifierNames[String(name)] else { return nil }
                modifiers.insert(modifier)
            }
        }
        self.init(modifiers: modifiers, key: keyPart)
    }

    /// The number of a function key name such as `f5`, or nil.
    public static func functionKeyNumber(_ key: String) -> Int? {
        guard key.hasPrefix("f"), let number = Int(key.dropFirst()), (1...20).contains(number) else { return nil }
        return number
    }

    public var description: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    private static let keySymbols = [
        "enter": "↩", "tab": "⇥", "space": "Space", "escape": "⎋", "delete": "⌫",
        "up": "↑", "down": "↓", "left": "←", "right": "→",
    ]

    /// The chord as the menus draw it, such as `⇧⌘D`.
    public var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + (Self.keySymbols[key] ?? key.uppercased())
    }

    /// True for a chord a menu item can answer to. The menus are only asked
    /// about presses with Command held; anything else, such as `opt+shift+[`,
    /// goes straight to whatever has the keyboard as typing.
    public var reachesMenus: Bool { modifiers.contains(.command) }

    /// False for a chord that would swallow ordinary typing if it were bound.
    public var isSafeToBind: Bool {
        !modifiers.isDisjoint(with: [.command, .control, .option]) || Self.functionKeyNumber(key) != nil
    }
}
