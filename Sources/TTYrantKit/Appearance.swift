import Foundation

/// How the app and its terminals look. The app's part is the font of its
/// own text: tab titles and the status bar. The rest is the shell's: what a
/// terminal draws. A nil font family is the system font (monospaced for
/// terminals), and a nil color is the default one below.
///
/// The file is JSON:
/// `{"app": {"font": {"family": "Helvetica Neue", "size": 13}}, "diff": {"font": {"family": "Monaco", "size": 12}}, "font": {"family": "Menlo", "size": 13, "bold": false}, "cursor": {"shape": "block", "blink": true}, "colors": {"theme": "nord", "foreground": "#d2d4da", "background": "#17191d", "cursor": "#ff9f0a", "ansi": [16 colors]}}`
/// and every key is optional.
public struct Appearance: Equatable, Sendable {
    public static let defaultFontSize = 13.0
    public static let fontSizeRange = 6.0...72.0
    public static let defaultAppFontSize = 13.0
    /// Kept to what the tab bar and the status bar have room for.
    public static let appFontSizeRange = 10.0...16.0

    /// The font of the app's own text.
    public var appFontFamily: String?
    public var appFontSize = Appearance.defaultAppFontSize
    /// The font of the code in the Diff panel, monospaced or not.
    public var diffFontFamily = Appearance.defaultDiffFontFamily
    public var diffFontSize = Appearance.defaultDiffFontSize
    public static let defaultDiffFontFamily = "Monaco"
    public static let defaultDiffFontSize = 12.0
    public static let diffFontSizeRange = 8.0...24.0
    /// The context use, in percent, from which an agent is marked as due a
    /// `/clear`. Zero never marks one.
    public var agentClearPercent = Appearance.defaultAgentClearPercent
    public static let defaultAgentClearPercent = 80.0
    public static let agentClearPercentRange = 50.0...95.0
    /// Minutes a query tab's database connection may sit unused before it is
    /// closed, to spare the server. Zero keeps it open.
    public var databaseIdleMinutes = Appearance.defaultDatabaseIdleMinutes
    public static let defaultDatabaseIdleMinutes = 5.0
    public static let databaseIdleMinutesRange = 1.0...1440.0

    public var fontFamily: String?
    public var fontSize = Appearance.defaultFontSize
    /// Whether text a program marks as bold is drawn in a heavier font.
    public var boldFont = false
    /// Whether text selected in the terminal goes to the clipboard as soon
    /// as the selection is made.
    public var copyOnSelect = false
    /// Whether the cursor blinks or stays solid. A program can still ask
    /// for its own cursor; this is what it gets otherwise.
    public var cursorBlinks = true
    public var cursorShape = CursorShape.block
    /// The theme the file names (`Theme.id`); nil is the standard one.
    public var themeID: String?
    /// Colors as `#rrggbb`, each one the file's own in place of the theme's.
    public var foreground: String?
    public var background: String?
    public var cursor: String?
    /// How solid the terminals' background is, from 1, solid, down: what is
    /// behind the window shows through it. Text stays as it is.
    public var backgroundOpacity = 1.0
    public static let backgroundOpacityRange = 0.3...1.0
    /// Whether what shows through the background is blurred.
    public var backgroundBlur = false
    /// True when the window has to let something show through.
    public var isTranslucent: Bool { backgroundOpacity < 1 }
    /// The 16 ANSI colors, when the file gives its own.
    public var palette: [String]?

    /// Whether the theme follows the system's light and dark mode: `theme`
    /// in dark mode, `lightTheme` in light mode.
    public var matchesSystem = false
    /// The theme for the system's light mode (`Theme.id`); nil is Soft Light.
    public var lightThemeID: String?
    /// Whether the system is in dark mode. Not saved: the app sets it.
    public var systemIsDark = true

    /// The theme the file names, the only one unless it follows the system.
    public var chosenTheme: Theme { themeID.flatMap(Theme.named) ?? .standard }
    /// The theme for the system's light mode.
    public var lightTheme: Theme { lightThemeID.flatMap(Theme.named) ?? .softLight }
    /// The theme in use.
    public var theme: Theme { matchesSystem && !systemIsDark ? lightTheme : chosenTheme }
    /// The file's own colors are made for dark themes, and only used with one.
    public var usesOwnColors: Bool { !theme.isLight }
    /// The colors a terminal is drawn in: the file's own, else the theme's.
    public var textHex: String { (usesOwnColors ? foreground : nil) ?? theme.foreground }
    public var backgroundHex: String { (usesOwnColors ? background : nil) ?? theme.background }
    /// Nil leaves the cursor in the terminal's own color.
    public var cursorHex: String? { (usesOwnColors ? cursor : nil) ?? theme.cursor }
    public var ansiHexes: [String] { (usesOwnColors ? palette : nil) ?? theme.palette }
    /// True when the file has a color of its own on top of the theme.
    public var overridesThemeColors: Bool { ownColors != OwnColors() }

    /// The colors the file gives by itself, on top of the theme.
    public struct OwnColors: Equatable, Sendable {
        public var foreground: String?
        public var background: String?
        public var cursor: String?
        public var palette: [String]?
        public init() {}
    }

    public var ownColors: OwnColors {
        get {
            var colors = OwnColors()
            colors.foreground = foreground
            colors.background = background
            colors.cursor = cursor
            colors.palette = palette
            return colors
        }
        set {
            foreground = newValue.foreground
            background = newValue.background
            cursor = newValue.cursor
            palette = newValue.palette
        }
    }

    /// Switches to a theme and shows all of it: colors the file had of its
    /// own are dropped, unless it is light, as they are not used with it.
    public mutating func use(_ theme: Theme) {
        themeID = theme == .standard ? nil : theme.id
        guard !theme.isLight else { return }
        foreground = nil
        background = nil
        cursor = nil
        palette = nil
    }
    /// Picks the theme for the system's light mode. The file's own colors
    /// stay: they are not used with a light theme.
    public mutating func useLight(_ theme: Theme) {
        lightThemeID = theme == .softLight ? nil : theme.id
    }

    /// Entries of the file that were skipped, in plain words.
    public private(set) var problems: [String] = []

    public init(json: Data? = nil) {
        guard let json, !json.isEmpty else { return }
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            problems.append("The config file is not a JSON object; using the defaults.")
            return
        }
        if let agents = object["agents"] as? [String: Any], let percent = agents["clearAt"] as? Double {
            if percent == 0 || Self.agentClearPercentRange.contains(percent) {
                agentClearPercent = percent
            } else {
                problems.append("agents.clearAt must be 0, or between 50 and 95.")
            }
        }
        if let database = object["database"] as? [String: Any], let minutes = database["idleMinutes"] as? Double {
            if minutes == 0 || Self.databaseIdleMinutesRange.contains(minutes) {
                databaseIdleMinutes = minutes
            } else {
                problems.append("database.idleMinutes must be 0, or between 1 and 1440.")
            }
        }
        if let selection = object["selection"] as? [String: Any], let copy = selection["copy"] as? Bool {
            copyOnSelect = copy
        }
        if let app = object["app"] as? [String: Any], let font = app["font"] as? [String: Any] {
            if let family = font["family"] as? String, !family.isEmpty { appFontFamily = family }
            if let size = font["size"] as? Double {
                if Self.appFontSizeRange.contains(size) {
                    appFontSize = size
                } else {
                    problems.append("app.font.size must be between 10 and 16.")
                }
            }
        }
        if let diff = object["diff"] as? [String: Any], let font = diff["font"] as? [String: Any] {
            if let family = font["family"] as? String, !family.isEmpty { diffFontFamily = family }
            if let size = font["size"] as? Double {
                if Self.diffFontSizeRange.contains(size) {
                    diffFontSize = size
                } else {
                    problems.append("diff.font.size must be between 8 and 24.")
                }
            }
        }
        if let font = object["font"] as? [String: Any] {
            if let family = font["family"] as? String, !family.isEmpty { fontFamily = family }
            if let size = font["size"] as? Double {
                if Self.fontSizeRange.contains(size) {
                    fontSize = size
                } else {
                    problems.append("font.size must be between 6 and 72.")
                }
            }
            if let bold = font["bold"] as? Bool { boldFont = bold }
        }
        if let cursor = object["cursor"] as? [String: Any] {
            if let blink = cursor["blink"] as? Bool { cursorBlinks = blink }
            if let shape = cursor["shape"] {
                if let known = (shape as? String).flatMap(CursorShape.init(rawValue:)) {
                    cursorShape = known
                } else {
                    let names = CursorShape.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
                    problems.append("cursor.shape must be one of \(names).")
                }
            }
        }
        if let colors = object["colors"] as? [String: Any] {
            if let theme = colors["theme"] {
                if let known = (theme as? String).flatMap(Theme.named) {
                    themeID = known == .standard ? nil : known.id
                } else {
                    let names = Theme.all.map { "\"\($0.id)\"" }.joined(separator: ", ")
                    problems.append("colors.theme must be one of \(names).")
                }
            }
            if let match = colors["matchSystem"] as? Bool { matchesSystem = match }
            if let light = colors["lightTheme"] {
                if let known = (light as? String).flatMap(Theme.named), known.isLight {
                    lightThemeID = known == .softLight ? nil : known.id
                } else {
                    let names = Theme.all.filter(\.isLight).map { "\"\($0.id)\"" }.joined(separator: ", ")
                    problems.append("colors.lightTheme must be one of \(names).")
                }
            }
            foreground = color("foreground", in: colors)
            background = color("background", in: colors)
            cursor = color("cursor", in: colors)
            if let opacity = colors["backgroundOpacity"] as? Double {
                if Self.backgroundOpacityRange.contains(opacity) {
                    backgroundOpacity = opacity
                } else {
                    problems.append("colors.backgroundOpacity must be between 0.3 and 1.")
                }
            }
            if let blur = colors["backgroundBlur"] as? Bool { backgroundBlur = blur }
            if let ansi = colors["ansi"] {
                let parsed = (ansi as? [String])?.compactMap { RGB(hex: $0)?.hex }
                if let parsed, parsed.count == 16 {
                    palette = parsed
                } else {
                    problems.append("colors.ansi must be a list of 16 colors such as \"#17191d\".")
                }
            }
        }
    }

    private mutating func color(_ name: String, in colors: [String: Any]) -> String? {
        guard let value = colors[name] else { return nil }
        guard let text = value as? String, let rgb = RGB(hex: text) else {
            problems.append("colors.\(name) must be a color such as \"#1e1e1e\".")
            return nil
        }
        return rgb.hex
    }

    /// These settings with the app's part put back to the defaults.
    public var withDefaultApp: Appearance {
        var copy = self
        copy.appFontFamily = nil
        copy.appFontSize = Self.defaultAppFontSize
        copy.diffFontFamily = Self.defaultDiffFontFamily
        copy.diffFontSize = Self.defaultDiffFontSize
        return copy
    }

    /// These settings with the shell's part put back to the defaults.
    public var withDefaultShell: Appearance {
        var copy = Appearance()
        copy.appFontFamily = appFontFamily
        copy.appFontSize = appFontSize
        copy.diffFontFamily = diffFontFamily
        copy.diffFontSize = diffFontSize
        copy.agentClearPercent = agentClearPercent
        copy.copyOnSelect = copyOnSelect
        copy.databaseIdleMinutes = databaseIdleMinutes
        copy.systemIsDark = systemIsDark
        copy.problems = problems
        return copy
    }

    public func encoded() -> Data {
        var font: [String: Any] = ["size": fontSize]
        font["family"] = fontFamily
        if boldFont { font["bold"] = true }
        var colors: [String: Any] = [:]
        colors["theme"] = themeID
        if matchesSystem { colors["matchSystem"] = true }
        colors["lightTheme"] = lightThemeID
        colors["foreground"] = foreground
        colors["background"] = background
        colors["cursor"] = cursor
        if backgroundOpacity != 1 { colors["backgroundOpacity"] = (backgroundOpacity * 100).rounded() / 100 }
        if backgroundBlur { colors["backgroundBlur"] = true }
        colors["ansi"] = palette
        var object: [String: Any] = ["font": font]
        var appFont: [String: Any] = [:]
        appFont["family"] = appFontFamily
        if appFontSize != Self.defaultAppFontSize { appFont["size"] = appFontSize }
        if !appFont.isEmpty { object["app"] = ["font": appFont] }
        var diffFont: [String: Any] = [:]
        if diffFontFamily != Self.defaultDiffFontFamily { diffFont["family"] = diffFontFamily }
        if diffFontSize != Self.defaultDiffFontSize { diffFont["size"] = diffFontSize }
        if !diffFont.isEmpty { object["diff"] = ["font": diffFont] }
        if agentClearPercent != Self.defaultAgentClearPercent { object["agents"] = ["clearAt": agentClearPercent] }
        if databaseIdleMinutes != Self.defaultDatabaseIdleMinutes {
            object["database"] = ["idleMinutes": databaseIdleMinutes]
        }
        if copyOnSelect { object["selection"] = ["copy": true] }
        var cursor: [String: Any] = [:]
        if !cursorBlinks { cursor["blink"] = false }
        if cursorShape != .block { cursor["shape"] = cursorShape.rawValue }
        if !cursor.isEmpty { object["cursor"] = cursor }
        if !colors.isEmpty { object["colors"] = colors }
        let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return (data ?? Data("{}".utf8)) + Data("\n".utf8)
    }
}

/// The cursor's shape, named as the config file names it.
public enum CursorShape: String, CaseIterable, Sendable {
    case block
    /// The outline of a block.
    case box
    case bar
    case underline
}

/// A color as three bytes, written `#rrggbb`.
public struct RGB: Equatable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init?(hex: String) {
        let text = hex.trimmingCharacters(in: .whitespaces)
        let digits = text.dropFirst()
        // UInt32 would also take a sign.
        guard text.hasPrefix("#"), digits.count == 6, digits.allSatisfy(\.isHexDigit),
            let value = UInt32(digits, radix: 16)
        else { return nil }
        self.init(red: UInt8(value >> 16), green: UInt8(value >> 8 & 0xff), blue: UInt8(value & 0xff))
    }

    /// Light enough that dark text reads on it.
    public var isLight: Bool {
        (0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)) / 255 > 0.5
    }

    public var hex: String {
        "#" + [red, green, blue].map { byte in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
    }
}

/// Text a binding types, as the settings window shows it: one line, with
/// `\n`, `\t`, `\e` and `\\` standing for newline, tab, escape and a backslash.
public enum SendText {
    public static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case "\u{1b}": result += "\\e"
            case "\\": result += "\\\\"
            default: result.append(character)
            }
        }
        return result
    }

    public static func unescaped(_ text: String) -> String {
        var result = ""
        var characters = text.makeIterator()
        while let character = characters.next() {
            guard character == "\\" else {
                result.append(character)
                continue
            }
            switch characters.next() {
            case "n": result += "\n"
            case "t": result += "\t"
            case "e": result += "\u{1b}"
            case "\\": result += "\\"
            case let other?: result += "\\" + String(other)
            case nil: result += "\\"
            }
        }
        return result
    }
}
