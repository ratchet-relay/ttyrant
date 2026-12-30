/// A part of the app with a color of its own, which each half of a theme can
/// set. In a theme's file it is under its group:
/// `"dark": {"agents": {"blocked": "#ff5555"}}`. One that is not set follows
/// the theme's other colors (see `Theme.Colors.color(of:on:)`).
public enum ThemePart: String, CaseIterable, Sendable {
    /// Without one it is the accent color of macOS.
    case accent = "window.accent"
    /// Those in `panels` are for the side panels and the tab bar. The terminals'
    /// background and the app's border make their own, to stay readable.
    case text = "panels.text"
    case secondaryText = "panels.secondaryText"
    case faintText = "panels.faintText"
    /// The bar behind the tabs, and what floats over the panels.
    case tabBar = "window.tabBar"
    case selectedRow = "window.selectedRow"
    /// A row under the pointer.
    case rowHover = "panels.rowHover"
    /// Around the panel or the terminal that has the keyboard.
    case keyboardOutline = "window.keyboardOutline"
    /// A box in a panel, such as a comment.
    case card = "panels.card"
    /// Lines between things, and around cards.
    case separator = "panels.separator"
    case success = "window.success"
    case failure = "window.failure"
    case warning = "window.warning"

    /// The agent of the pane that has the keyboard.
    case activeAgent = "agents.activeCard"
    case working = "agents.working"
    case blocked = "agents.blocked"
    case done = "agents.done"
    /// A turn that waits on its background work.
    case tasks = "agents.tasks"
    /// A finished turn nobody has looked at.
    case unread = "agents.unread"

    case turn = "turns.card"
    case turnHover = "turns.cardHover"
    case runningTurn = "turns.cardRunning"
    /// Changes that wait for a review.
    case review = "turns.review"

    case added = "changes.added"
    case deleted = "changes.deleted"
    case modified = "changes.modified"
    case renamed = "changes.renamed"
    /// The line over a hunk of a diff.
    case hunk = "changes.hunk"
    /// A pull request that has merged.
    case merged = "changes.merged"

    /// The object of a theme's file it is in.
    public var group: String { String(rawValue.prefix { $0 != "." }) }
    /// Its key there.
    public var key: String { String(rawValue.drop { $0 != "." }.dropFirst()) }

    public static let groups = ["window", "panels", "agents", "turns", "changes"]

    /// What a part looks like in a theme that does not set it.
    enum Default {
        /// As on a dark background; darker on a light one.
        case hue(String)
        /// A gray as on a dark background, 0 black and 1 white; turned over on a light one.
        case ink(Double, opacity: Double = 1)
        case follows(ThemePart, opacity: Double = 1)
        /// The color of another part, this far toward the text's side.
        case lifted(ThemePart, by: Double)
        case bar
        case raised
        case systemAccent
    }

    var fallback: Default {
        switch self {
        case .accent: .systemAccent
        case .text: .ink(0.88)
        case .secondaryText: .ink(0.6)
        case .faintText: .ink(0.48)
        case .tabBar: .bar
        case .rowHover: .raised
        case .selectedRow: .follows(.accent, opacity: 0.35)
        case .keyboardOutline: .follows(.accent)
        case .card: .ink(1, opacity: 0.04)
        case .separator: .ink(1, opacity: 0.1)
        case .success: .hue("#6bc77a")
        case .failure: .hue("#ed5c57")
        case .warning: .hue("#f2ad42")
        case .activeAgent: .follows(.selectedRow)
        case .working: .hue("#5c9ef2")
        case .blocked: .follows(.failure)
        case .done: .follows(.success)
        case .tasks: .hue("#a88cf2")
        case .unread: .follows(.warning)
        case .turn: .follows(.card)
        case .turnHover: .lifted(.turn, by: 0.045)
        case .runningTurn: .lifted(.turn, by: 0.025)
        case .review: .hue("#e6bf66")
        case .added: .hue("#8cc28f")
        case .deleted: .hue("#db8080")
        case .modified: .hue("#dbbd80")
        case .renamed: .hue("#8cbdc2")
        case .hunk: .hue("#8cb3e6")
        case .merged: .hue("#b08cf2")
        }
    }

    /// Where its color comes from in a theme that does not set it.
    public enum Source: Equatable, Sendable {
        case systemAccent
        /// The very color of another part.
        case same(ThemePart)
        /// A shade of another part's color.
        case shade(ThemePart)
    }

    /// Nil when it follows no other part, only the background.
    public var source: Source? {
        switch fallback {
        case .systemAccent: .systemAccent
        case .follows(let other, let opacity): opacity == 1 ? .same(other) : .shade(other)
        case .lifted(let other, _): .shade(other)
        case .hue, .ink, .bar, .raised: nil
        }
    }

    /// Whether it belongs to what it is drawn on: a gray or a fill. Those set
    /// for the panels do not fit the other backgrounds, which make their own.
    var isOfItsBackground: Bool {
        switch self {
        case .text, .secondaryText, .faintText, .tabBar, .rowHover, .card, .separator, .turn, .turnHover, .runningTurn: true
        default: false
        }
    }

    /// Whether it is a color drawn on the background, which must stand out from it.
    var isMark: Bool {
        switch self {
        case .selectedRow, .activeAgent: false
        default: !isOfItsBackground
        }
    }

    /// The least contrast it has with a selected row; nil for what is no text
    /// or mark. An agent's name comes before its status, and that before the
    /// branch and the time, so they are apart.
    var contrastOnRow: Double? {
        switch self {
        case .text: 4.5
        case .secondaryText, .working, .blocked, .done, .tasks: 3.7
        default: self == .faintText || isMark ? 3 : nil
        }
    }
}

/// What a part is drawn on. Each can be light while the others are dark.
public enum ThemeSurface: CaseIterable, Hashable, Sendable {
    /// The side panels and the tab bar.
    case panel
    /// The terminals, and the panes that share their background.
    case center
    /// The app's border: the selected tab, the strips and the status bar.
    case border
    /// A selected row of a panel, whose fill comes out as this color.
    case row(RGB)

    /// Those a theme has; a row's fill is only known when it is drawn.
    public static let allCases: [ThemeSurface] = [.panel, .center, .border]
}

/// The color of a part, as it is to be drawn.
public struct PartColor: Equatable, Sendable {
    /// Nil is the accent color of macOS.
    public var rgb: RGB?
    public var opacity: Double

    public init(rgb: RGB?, opacity: Double = 1) {
        self.rgb = rgb
        self.opacity = opacity
    }

    /// The color it comes out as on `background`, given the accent color of macOS.
    public func solid(on background: RGB, accent: RGB) -> RGB {
        let color = rgb ?? accent
        func channel(_ path: KeyPath<RGB, UInt8>) -> UInt8 {
            UInt8((Double(color[keyPath: path]) * opacity + Double(background[keyPath: path]) * (1 - opacity)).rounded())
        }
        return RGB(red: channel(\.red), green: channel(\.green), blue: channel(\.blue))
    }
}

extension Theme {
    /// Whether the half has a color of the user's own for the part, and not
    /// the one it was shipped with or follows.
    public func isSet(_ part: ThemePart, in half: KeyPath<Theme, Colors>) -> Bool {
        self[keyPath: half].parts[part] != Theme.builtIn(id)?[keyPath: half].parts[part]
    }

    /// The colors of an agent's usage the half goes back to: those it was
    /// shipped with, or the app's own for a theme of the user's.
    public func defaultUsage(in half: KeyPath<Theme, Colors>) -> UsageColors {
        Theme.builtIn(id)?[keyPath: half].usage ?? Appearance.defaultAgentUsageColors
    }

    /// Takes the user's color for the part back out of the half.
    public mutating func reset(_ part: ThemePart, in half: WritableKeyPath<Theme, Colors>) {
        self[keyPath: half].parts[part] = Theme.builtIn(id)?[keyPath: half].parts[part]
    }
}

extension Theme.Colors {
    public func background(of surface: ThemeSurface) -> RGB {
        let hex =
            switch surface {
            case .panel: panelBackground
            case .center: background
            case .border: appBorder
            case .row(let fill): fill.hex
            }
        return RGB(hex: hex) ?? RGB(red: 0, green: 0, blue: 0)
    }

    /// The color of a part: the one the theme sets, or else one worked out
    /// from its other colors. Off the panels, grays and fills always come from
    /// the background there, and text or a hue is moved only when it would not read on it.
    public func color(of part: ThemePart, on surface: ThemeSurface = .panel) -> PartColor {
        if case .row(let fill) = surface { return color(of: part, onRow: fill) }
        let background = background(of: surface)
        var color = plainColor(of: part, on: surface, background: background)
        if surface != .panel, part.isMark || part == .text || part == .secondaryText, color.opacity == 1, let rgb = color.rgb {
            color.rgb = rgb.readable(on: background, toward: part.isMark ? Self.farther(from: background) : Self.ink(1, on: background))
        }
        return color
    }

    /// The color of a part as the app draws it. On the panels too, one that is
    /// drawn on them is moved when it would not read: panels of a middle tone,
    /// as an imported theme can have, are not what it was made for. Settings
    /// shows the one the theme has, `color(of:on:)`.
    public func drawnColor(of part: ThemePart, on surface: ThemeSurface = .panel) -> PartColor {
        var color = color(of: part, on: surface)
        guard surface == .panel, part.isMark, color.opacity == 1, let rgb = color.rgb else { return color }
        let panel = background(of: .panel)
        if rgb.contrast(with: panel) < 3 { color.rgb = rgb.readable(on: panel, toward: Self.farther(from: panel)) }
        return color
    }

    /// Whether text on a selected row is dark: as on the panels, unless it
    /// could not read that way.
    public func takesDarkText(onRow fill: RGB) -> Bool {
        let isLight = background(of: .panel).isLight
        let usual = Self.ink(1, on: background(of: .panel))
        return usual.contrast(with: fill) >= 4.5 ? isLight : !isLight
    }

    /// The color on the panels, moved only when it would not read on the row.
    private func color(of part: ThemePart, onRow fill: RGB) -> PartColor {
        var color = color(of: part)
        guard let contrast = part.contrastOnRow, color.opacity == 1, var rgb = color.rgb else { return color }
        let isDark = takesDarkText(onRow: fill)
        func ink(_ white: Double) -> RGB { Self.gray(isDark ? 1 - white : white) }
        // A gray made for the other side is turned over, to keep its place among the grays.
        if isDark != background(of: .panel).isLight, case .ink(let white, _) = part.fallback { rgb = ink(white) }
        color.rgb = rgb.readable(on: fill, toward: ink(1), contrast: contrast, steps: 50)
        return color
    }

    private func plainColor(of part: ThemePart, on surface: ThemeSurface, background: RGB) -> PartColor {
        if surface == .panel || !part.isOfItsBackground, let own = parts[part].flatMap(RGB.init(hex:)) {
            return PartColor(rgb: own)
        }
        switch part.fallback {
        case .systemAccent: return PartColor(rgb: nil)
        case .bar: return PartColor(rgb: ChromeShades(background: background).bar)
        case .raised: return PartColor(rgb: ChromeShades(background: background).tab)
        case .ink(let white, let opacity): return PartColor(rgb: Self.ink(white, on: background), opacity: opacity)
        case .hue(let hex):
            guard let hue = RGB(hex: hex) else { return PartColor(rgb: Self.ink(0.6, on: background)) }
            return PartColor(rgb: background.isLight ? ChromeShades.drop(hue, by: 0.38) : hue)
        case .follows(let other, let opacity):
            var color = plainColor(of: other, on: surface, background: background)
            color.opacity *= opacity
            return color
        case .lifted(let other, let amount):
            let color = plainColor(of: other, on: surface, background: background)
            // A wash gets stronger; a solid color moves the same way.
            guard color.opacity == 1, let rgb = color.rgb else {
                return PartColor(rgb: color.rgb, opacity: min(1, color.opacity + amount))
            }
            return PartColor(rgb: background.isLight ? ChromeShades.drop(rgb, by: amount) : ChromeShades.lift(rgb, by: amount))
        }
    }

    /// Black or white, whichever stands out more. Not the side the text is on:
    /// on a middle tone white can be so near that every mark would end up white.
    private static func farther(from background: RGB) -> RGB { gray(background.readsBetterInBlack ? 0 : 1) }

    private static func ink(_ white: Double, on background: RGB) -> RGB {
        gray(background.isLight ? 1 - white : white)
    }

    private static func gray(_ white: Double) -> RGB {
        let byte = UInt8((white * 255).rounded())
        return RGB(red: byte, green: byte, blue: byte)
    }
}
