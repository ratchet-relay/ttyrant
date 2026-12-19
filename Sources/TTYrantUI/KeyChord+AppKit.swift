import AppKit
import TTYrantKit

extension KeyChord {
    private static let keyCodeNames: [UInt16: String] = [
        36: "enter", 76: "enter", 48: "tab", 49: "space", 53: "escape", 51: "delete",
        126: "up", 125: "down", 123: "left", 124: "right",
    ]

    private static let menuCharacters: [String: Int] = [
        "enter": 0x0d, "tab": 0x09, "space": 0x20, "escape": 0x1b, "delete": 0x08,
        "up": NSUpArrowFunctionKey, "down": NSDownArrowFunctionKey,
        "left": NSLeftArrowFunctionKey, "right": NSRightArrowFunctionKey,
    ]

    /// The chord a key press stands for, ignoring what Shift does to the character.
    init?(event: NSEvent) {
        var modifiers: Modifiers = []
        let flags = event.modifierFlags
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }

        if let name = Self.keyCodeNames[event.keyCode] {
            self.init(modifiers: modifiers, key: name)
            return
        }
        guard let characters = event.characters(byApplyingModifiers: []), let scalar = characters.unicodeScalars.first
        else { return nil }
        let value = Int(scalar.value)
        if (NSF1FunctionKey...NSF20FunctionKey).contains(value) {
            self.init(modifiers: modifiers, key: "f\(value - NSF1FunctionKey + 1)")
        } else {
            self.init(modifiers: modifiers, key: characters)
        }
    }

    var menuKeyEquivalent: String {
        if let code = Self.menuCharacters[key], let scalar = UnicodeScalar(code) {
            return String(Character(scalar))
        }
        if let number = Self.functionKeyNumber(key), let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
            return String(Character(scalar))
        }
        return key
    }

    var menuModifierMask: NSEvent.ModifierFlags {
        var mask: NSEvent.ModifierFlags = []
        if modifiers.contains(.control) { mask.insert(.control) }
        if modifiers.contains(.option) { mask.insert(.option) }
        if modifiers.contains(.shift) { mask.insert(.shift) }
        if modifiers.contains(.command) { mask.insert(.command) }
        return mask
    }
}
