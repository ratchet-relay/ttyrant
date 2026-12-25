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
    /// Whether closing the tab on show goes back to the one that was on show
    /// before it, in whichever workspace of the window.
    public var closingReturnsToLastTab = false
    /// The font of the code in the Diff panel, monospaced or not.
    public var diffFontFamily = Appearance.defaultDiffFontFamily
    public var diffFontSize = Appearance.defaultDiffFontSize
    public static let defaultDiffFontFamily = "Monaco"
    public static let defaultDiffFontSize = 12.0
    public static let diffFontSizeRange = 8.0...24.0
    /// Whether a long line in the Diff panel wraps, or runs on to be
    /// scrolled to.
    public var diffWraps = true
    /// The unchanged lines shown around each change.
    public var diffContextLines = Appearance.defaultDiffContextLines
    public static let defaultDiffContextLines = 3
    public static let diffContextLinesRange = 0...20
    /// Whether changes only to whitespace are left out of a diff.
    public var diffIgnoresWhitespace = false
    /// Whether code in a language the app knows is colored.
    public var diffColorsSyntax = true

    /// Whether the Git panel lists files git does not track.
    public var gitShowsUntracked = true
    /// Whether discarding changes asks first.
    public var gitConfirmsDiscard = true
    /// Whether the commit box says when a line of the message runs long.
    public var gitMessageGuide = false
    /// The lengths the commit box holds a message's lines to.
    public static let commitSubjectLength = 50
    public static let commitBodyLength = 72

    /// How many lines of what an agent is doing its row in the Agents
    /// panel shows.
    public var agentActivityLines = Appearance.defaultAgentActivityLines
    public static let defaultAgentActivityLines = 3
    public static let agentActivityLinesRange = 1...5
    /// Whether each agent's row in the Agents panel says how many of its
    /// turns are left to review.
    public var agentShowsReviewCount = true
    /// Whether sending a review's comments to Claude also submits them,
    /// rather than leaving them typed in for the user to send.
    public var agentSubmitsReview = false
    /// Whether an idle session is told, and so woken, when a pull request it
    /// opened is merged, closed, fails its checks or leaves the merge queue.
    public var agentTellsPullRequestNews = false

    /// Whether the GitHub CLI's sign-in is used where an organization has not
    /// approved TTYrant. It goes around what the organization decided, so it
    /// can be turned off.
    public var gitHubFallsBackToCLI = true

    /// Whether the Connections panel lists a database's system schemas.
    public var connectionsShowSystemSchemas = false
    /// Whether turning a connection on opens the database it is on.
    public var connectionsOpenCurrentDatabase = false
    /// The context use, in percent, from which an agent is marked as due a
    /// `/clear`. Zero never marks one.
    public var agentClearPercent = Appearance.defaultAgentClearPercent
    public static let defaultAgentClearPercent = 80.0
    public static let agentClearPercentRange = 50.0...95.0
    /// Whether that mark goes by the tokens the context holds rather than
    /// its share of the window: the same on every window size.
    public var agentClearByTokens = false
    /// The tokens from which an agent is marked, when it goes by them.
    public var agentClearTokens = Appearance.defaultAgentClearTokens
    public static let defaultAgentClearTokens = 180_000
    public static let agentClearTokensRange = 50_000...900_000
    /// Whether the Agents panel shows a bar of each agent's usage toward
    /// the `/clear` mark.
    public var agentUsageBar = true
    /// Whether a line runs around the terminals as the selected pane's
    /// agent's usage grows, closing all the way around at the `/clear` mark.
    public var agentUsageBorder = false
    /// How thick that line is, in points.
    public var agentUsageBorderWidth = Appearance.defaultAgentUsageBorderWidth
    public static let defaultAgentUsageBorderWidth = 0.75
    public static let agentUsageBorderWidthRange = 0.25...3.0
    /// The colors of usage toward the `/clear` mark: with room to spare,
    /// halfway, and at the mark. Between them the color blends.
    public var agentUsageColors = Appearance.defaultAgentUsageColors
    public static let defaultAgentUsageColors = UsageColors(
        start: RGB(red: 0x9a, green: 0xd9, blue: 0xa4), middle: RGB(red: 0xf2, green: 0xdc, blue: 0x8b),
        full: RGB(red: 0xf0, green: 0x9a, blue: 0x9a))
    /// The rule for marking an agent as due a `/clear`.
    public var agentClearMark: ClearMark {
        ClearMark(percent: agentClearPercent, tokens: agentClearByTokens ? agentClearTokens : nil)
    }
    /// Minutes a query tab's database connection may sit unused before it is
    /// closed, to spare the server. Zero keeps it open.
    public var databaseIdleMinutes = Appearance.defaultDatabaseIdleMinutes
    public static let defaultDatabaseIdleMinutes = 5.0
    public static let databaseIdleMinutesRange = 1.0...1440.0
    /// Rows a query tab shows when the query does not end in its own LIMIT.
    public var databaseRowLimit = Appearance.defaultDatabaseRowLimit
    public static let defaultDatabaseRowLimit = 1_000
    public static let databaseRowLimitRange = 1...1_000_000
    /// Rows a query tab shows at most, whatever LIMIT the query ends in:
    /// every row is held in memory as text for the grid.
    public var databaseMaxRows = Appearance.defaultDatabaseMaxRows
    public static let defaultDatabaseMaxRows = 100_000
    public static let databaseMaxRowsRange = 1...10_000_000
    /// Whether the query editor helps as a query is typed. Off, it does none
    /// of it, whatever the two below say; they keep their values.
    public var databaseCompletes = true
    /// Whether what it suggests includes what is in the database: schemas,
    /// tables, columns and the user's own functions.
    public var databaseCompletesObjects = true
    /// Whether it shows what a call takes while one is written.
    public var databaseHintsParameters = true

    public var fontFamily: String?
    public var fontSize = Appearance.defaultFontSize
    /// Whether text a program marks as bold is drawn in a heavier font.
    public var boldFont = false
    /// Whether text selected in the terminal goes to the clipboard as soon
    /// as the selection is made.
    public var copyOnSelect = false
    /// Lines a terminal keeps above its screen, to scroll back to and to
    /// search. 5,000 take 6 MB in a pane 100 columns wide, 10 in one of 200.
    public var scrollbackLines = Appearance.defaultScrollbackLines
    public static let defaultScrollbackLines = 5_000
    public static let scrollbackLinesRange = 100...100_000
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
    public var selection: String?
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
    /// Behind selected text. A theme without one gets a shade of the background in use.
    public var selectionHex: String {
        if let selection = (usesOwnColors ? selection : nil) ?? theme.selection { return selection }
        guard let background = RGB(hex: backgroundHex) else { return theme.foreground }
        return ChromeShades.selection(on: background).hex
    }
    /// Selected text: black or white, whichever reads better on the selection.
    public var selectionTextHex: String {
        RGB(hex: selectionHex)?.readsBetterInBlack == false ? "#ffffff" : "#000000"
    }
    public var ansiHexes: [String] { (usesOwnColors ? palette : nil) ?? theme.palette }
    /// True when the file has a color of its own on top of the theme.
    public var overridesThemeColors: Bool { ownColors != OwnColors() }

    /// The colors the file gives by itself, on top of the theme.
    public struct OwnColors: Equatable, Sendable {
        public var foreground: String?
        public var background: String?
        public var cursor: String?
        public var selection: String?
        public var palette: [String]?
        public init() {}
    }

    public var ownColors: OwnColors {
        get {
            var colors = OwnColors()
            colors.foreground = foreground
            colors.background = background
            colors.cursor = cursor
            colors.selection = selection
            colors.palette = palette
            return colors
        }
        set {
            foreground = newValue.foreground
            background = newValue.background
            cursor = newValue.cursor
            selection = newValue.selection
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
        selection = nil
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
        if let tabs = object["tabs"] as? [String: Any] {
            if let returns = tabs["returnToLastUsed"] as? Bool { closingReturnsToLastTab = returns }
        }
        if let accounts = object["accounts"] as? [String: Any], let falls = accounts["gitHubCLIFallback"] as? Bool {
            gitHubFallsBackToCLI = falls
        }
        if let agents = object["agents"] as? [String: Any] {
            if let percent = agents["clearAt"] as? Double {
                if percent == 0 || Self.agentClearPercentRange.contains(percent) {
                    agentClearPercent = percent
                } else {
                    problems.append("agents.clearAt must be 0, or between 50 and 95.")
                }
            }
            if let tokens = agents["clearAtTokens"] as? Int {
                if Self.agentClearTokensRange.contains(tokens) {
                    agentClearTokens = tokens
                } else {
                    problems.append("agents.clearAtTokens must be between 50000 and 900000.")
                }
            }
            if let measure = agents["clearBy"] as? String {
                switch measure {
                case "percent": agentClearByTokens = false
                case "tokens": agentClearByTokens = true
                default: problems.append("agents.clearBy must be \"percent\" or \"tokens\".")
                }
            }
            if let lines = number("activityLines", in: agents, within: Self.agentActivityLinesRange, at: "agents.activityLines") {
                agentActivityLines = lines
            }
            if let count = agents["reviewCount"] as? Bool { agentShowsReviewCount = count }
            if let submits = agents["submitsReview"] as? Bool { agentSubmitsReview = submits }
            if let tells = agents["pullRequestNews"] as? Bool { agentTellsPullRequestNews = tells }
            if let bar = agents["usageBar"] as? Bool { agentUsageBar = bar }
            if let border = agents["usageBorder"] as? Bool { agentUsageBorder = border }
            if let width = agents["usageBorderWidth"] {
                if let width = width as? Double, Self.agentUsageBorderWidthRange.contains(width) {
                    // Settings move in quarter points.
                    agentUsageBorderWidth = (width * 4).rounded() / 4
                } else {
                    problems.append("agents.usageBorderWidth must be from 0.25 to 3.")
                }
            }
            if let colors = agents["usageColors"] {
                if let hexes = colors as? [String], hexes.count == 3, case let stops = hexes.compactMap(RGB.init(hex:)),
                    stops.count == 3
                {
                    agentUsageColors = UsageColors(start: stops[0], middle: stops[1], full: stops[2])
                } else {
                    problems.append("agents.usageColors must be three colors, such as \"#9ad9a4\".")
                }
            }
        }
        if let database = object["database"] as? [String: Any] {
            if let minutes = database["idleMinutes"] as? Double {
                if minutes == 0 || Self.databaseIdleMinutesRange.contains(minutes) {
                    databaseIdleMinutes = minutes
                } else {
                    problems.append("database.idleMinutes must be 0, or between 1 and 1440.")
                }
            }
            if let rows = database["rowLimit"] as? Int {
                if Self.databaseRowLimitRange.contains(rows) {
                    databaseRowLimit = rows
                } else {
                    problems.append("database.rowLimit must be between 1 and 1000000.")
                }
            }
            if let rows = database["maxRows"] as? Int {
                if Self.databaseMaxRowsRange.contains(rows) {
                    databaseMaxRows = rows
                } else {
                    problems.append("database.maxRows must be between 1 and 10000000.")
                }
            }
            if let completes = database["autocomplete"] as? Bool { databaseCompletes = completes }
            if let objects = database["autocompleteObjects"] as? Bool { databaseCompletesObjects = objects }
            if let hints = database["parameterHints"] as? Bool { databaseHintsParameters = hints }
        }
        if let selection = object["selection"] as? [String: Any], let copy = selection["copy"] as? Bool {
            copyOnSelect = copy
        }
        if let scrollback = object["scrollback"] as? [String: Any],
            let lines = number("lines", in: scrollback, within: Self.scrollbackLinesRange, at: "scrollback.lines")
        {
            scrollbackLines = lines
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
        if let diff = object["diff"] as? [String: Any] {
            if let font = diff["font"] as? [String: Any] {
                if let family = font["family"] as? String, !family.isEmpty { diffFontFamily = family }
                if let size = font["size"] as? Double {
                    if Self.diffFontSizeRange.contains(size) {
                        diffFontSize = size
                    } else {
                        problems.append("diff.font.size must be between 8 and 24.")
                    }
                }
            }
            if let wrap = diff["wrap"] as? Bool { diffWraps = wrap }
            if let context = number("context", in: diff, within: Self.diffContextLinesRange, at: "diff.context") {
                diffContextLines = context
            }
            if let ignore = diff["ignoreWhitespace"] as? Bool { diffIgnoresWhitespace = ignore }
            if let syntax = diff["syntax"] as? Bool { diffColorsSyntax = syntax }
        }
        if let git = object["git"] as? [String: Any] {
            if let untracked = git["untracked"] as? Bool { gitShowsUntracked = untracked }
            if let confirm = git["confirmDiscard"] as? Bool { gitConfirmsDiscard = confirm }
            if let guide = git["messageGuide"] as? Bool { gitMessageGuide = guide }
        }
        if let connections = object["connections"] as? [String: Any] {
            if let system = connections["systemSchemas"] as? Bool { connectionsShowSystemSchemas = system }
            if let open = connections["openCurrentDatabase"] as? Bool { connectionsOpenCurrentDatabase = open }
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
            selection = color("selection", in: colors)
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

    /// A whole number in its range, or nil with the problem noted.
    private mutating func number(
        _ name: String, in object: [String: Any], within range: ClosedRange<Int>, at path: String
    ) -> Int? {
        guard let value = object[name] else { return nil }
        guard let double = value as? Double, double.rounded() == double, range.contains(Int(double)) else {
            problems.append("\(path) must be a whole number from \(range.lowerBound) to \(range.upperBound).")
            return nil
        }
        return Int(double)
    }

    private mutating func color(_ name: String, in colors: [String: Any]) -> String? {
        guard let value = colors[name] else { return nil }
        guard let text = value as? String, let rgb = RGB(hex: text) else {
            problems.append("colors.\(name) must be a color such as \"#1e1e1e\".")
            return nil
        }
        return rgb.hex
    }

    /// These settings with the Appearance page's part put back to the
    /// defaults: the theme, which colors the whole window, and the app's font.
    public var withDefaultAppearance: Appearance {
        let defaults = Appearance()
        var copy = self
        copy.themeID = defaults.themeID
        copy.matchesSystem = defaults.matchesSystem
        copy.lightThemeID = defaults.lightThemeID
        copy.appFontFamily = defaults.appFontFamily
        copy.appFontSize = defaults.appFontSize
        return copy
    }

    /// These settings with the Terminal page's part put back to the
    /// defaults: how a terminal looks on top of the theme, and how it acts.
    public var withDefaultTerminal: Appearance {
        let defaults = Appearance()
        var copy = self
        copy.fontFamily = defaults.fontFamily
        copy.fontSize = defaults.fontSize
        copy.boldFont = defaults.boldFont
        copy.ownColors = defaults.ownColors
        copy.backgroundOpacity = defaults.backgroundOpacity
        copy.backgroundBlur = defaults.backgroundBlur
        copy.cursorShape = defaults.cursorShape
        copy.cursorBlinks = defaults.cursorBlinks
        copy.copyOnSelect = defaults.copyOnSelect
        copy.scrollbackLines = defaults.scrollbackLines
        return copy
    }

    /// These settings with the Git page's part put back to the defaults:
    /// the Git panel's own, and how its diffs are shown.
    public var withDefaultGit: Appearance {
        let defaults = Appearance()
        var copy = self
        copy.diffFontFamily = defaults.diffFontFamily
        copy.diffFontSize = defaults.diffFontSize
        copy.diffWraps = defaults.diffWraps
        copy.diffContextLines = defaults.diffContextLines
        copy.diffIgnoresWhitespace = defaults.diffIgnoresWhitespace
        copy.diffColorsSyntax = defaults.diffColorsSyntax
        copy.gitShowsUntracked = defaults.gitShowsUntracked
        copy.gitConfirmsDiscard = defaults.gitConfirmsDiscard
        copy.gitMessageGuide = defaults.gitMessageGuide
        return copy
    }

    /// These settings with the Agents page's part put back to the defaults.
    public var withDefaultAgents: Appearance {
        let defaults = Appearance()
        var copy = self
        copy.agentClearPercent = defaults.agentClearPercent
        copy.agentClearByTokens = defaults.agentClearByTokens
        copy.agentClearTokens = defaults.agentClearTokens
        copy.agentUsageBar = defaults.agentUsageBar
        copy.agentUsageBorder = defaults.agentUsageBorder
        copy.agentUsageBorderWidth = defaults.agentUsageBorderWidth
        copy.agentUsageColors = defaults.agentUsageColors
        copy.agentActivityLines = defaults.agentActivityLines
        copy.agentShowsReviewCount = defaults.agentShowsReviewCount
        copy.agentSubmitsReview = defaults.agentSubmitsReview
        copy.agentTellsPullRequestNews = defaults.agentTellsPullRequestNews
        return copy
    }

    /// These settings with the Databases page's part put back to the
    /// defaults: query tabs' and the Connections panel's.
    public var withDefaultDatabases: Appearance {
        let defaults = Appearance()
        var copy = self
        copy.connectionsShowSystemSchemas = defaults.connectionsShowSystemSchemas
        copy.connectionsOpenCurrentDatabase = defaults.connectionsOpenCurrentDatabase
        copy.databaseIdleMinutes = Self.defaultDatabaseIdleMinutes
        copy.databaseRowLimit = Self.defaultDatabaseRowLimit
        copy.databaseMaxRows = Self.defaultDatabaseMaxRows
        copy.databaseCompletes = defaults.databaseCompletes
        copy.databaseCompletesObjects = defaults.databaseCompletesObjects
        copy.databaseHintsParameters = defaults.databaseHintsParameters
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
        colors["selection"] = selection
        if backgroundOpacity != 1 { colors["backgroundOpacity"] = (backgroundOpacity * 100).rounded() / 100 }
        if backgroundBlur { colors["backgroundBlur"] = true }
        colors["ansi"] = palette
        var object: [String: Any] = ["font": font]
        var appFont: [String: Any] = [:]
        appFont["family"] = appFontFamily
        if appFontSize != Self.defaultAppFontSize { appFont["size"] = appFontSize }
        if !appFont.isEmpty { object["app"] = ["font": appFont] }
        let defaults = Appearance()
        if closingReturnsToLastTab != defaults.closingReturnsToLastTab {
            object["tabs"] = ["returnToLastUsed": closingReturnsToLastTab]
        }
        var diffFont: [String: Any] = [:]
        if diffFontFamily != defaults.diffFontFamily { diffFont["family"] = diffFontFamily }
        if diffFontSize != defaults.diffFontSize { diffFont["size"] = diffFontSize }
        var diff: [String: Any] = [:]
        if !diffFont.isEmpty { diff["font"] = diffFont }
        if diffWraps != defaults.diffWraps { diff["wrap"] = diffWraps }
        if diffContextLines != defaults.diffContextLines { diff["context"] = diffContextLines }
        if diffIgnoresWhitespace != defaults.diffIgnoresWhitespace { diff["ignoreWhitespace"] = diffIgnoresWhitespace }
        if diffColorsSyntax != defaults.diffColorsSyntax { diff["syntax"] = diffColorsSyntax }
        if !diff.isEmpty { object["diff"] = diff }
        var git: [String: Any] = [:]
        if gitShowsUntracked != defaults.gitShowsUntracked { git["untracked"] = gitShowsUntracked }
        if gitConfirmsDiscard != defaults.gitConfirmsDiscard { git["confirmDiscard"] = gitConfirmsDiscard }
        if gitMessageGuide != defaults.gitMessageGuide { git["messageGuide"] = gitMessageGuide }
        if !git.isEmpty { object["git"] = git }
        var agents: [String: Any] = [:]
        if agentClearPercent != defaults.agentClearPercent { agents["clearAt"] = agentClearPercent }
        if agentClearByTokens != defaults.agentClearByTokens { agents["clearBy"] = agentClearByTokens ? "tokens" : "percent" }
        if agentClearTokens != defaults.agentClearTokens { agents["clearAtTokens"] = agentClearTokens }
        if agentUsageBar != defaults.agentUsageBar { agents["usageBar"] = agentUsageBar }
        if agentUsageBorder != defaults.agentUsageBorder { agents["usageBorder"] = agentUsageBorder }
        if agentUsageBorderWidth != defaults.agentUsageBorderWidth { agents["usageBorderWidth"] = agentUsageBorderWidth }
        if agentUsageColors != defaults.agentUsageColors {
            agents["usageColors"] = [agentUsageColors.start, agentUsageColors.middle, agentUsageColors.full].map(\.hex)
        }
        if agentActivityLines != defaults.agentActivityLines { agents["activityLines"] = agentActivityLines }
        if agentShowsReviewCount != defaults.agentShowsReviewCount { agents["reviewCount"] = agentShowsReviewCount }
        if agentSubmitsReview != defaults.agentSubmitsReview { agents["submitsReview"] = agentSubmitsReview }
        if agentTellsPullRequestNews != defaults.agentTellsPullRequestNews {
            agents["pullRequestNews"] = agentTellsPullRequestNews
        }
        if !agents.isEmpty { object["agents"] = agents }
        if gitHubFallsBackToCLI != defaults.gitHubFallsBackToCLI {
            object["accounts"] = ["gitHubCLIFallback": gitHubFallsBackToCLI]
        }
        var connections: [String: Any] = [:]
        if connectionsShowSystemSchemas != defaults.connectionsShowSystemSchemas {
            connections["systemSchemas"] = connectionsShowSystemSchemas
        }
        if connectionsOpenCurrentDatabase != defaults.connectionsOpenCurrentDatabase {
            connections["openCurrentDatabase"] = connectionsOpenCurrentDatabase
        }
        if !connections.isEmpty { object["connections"] = connections }
        var database: [String: Any] = [:]
        if databaseIdleMinutes != Self.defaultDatabaseIdleMinutes { database["idleMinutes"] = databaseIdleMinutes }
        if databaseRowLimit != Self.defaultDatabaseRowLimit { database["rowLimit"] = databaseRowLimit }
        if databaseMaxRows != Self.defaultDatabaseMaxRows { database["maxRows"] = databaseMaxRows }
        if databaseCompletes != defaults.databaseCompletes { database["autocomplete"] = databaseCompletes }
        if databaseCompletesObjects != defaults.databaseCompletesObjects {
            database["autocompleteObjects"] = databaseCompletesObjects
        }
        if databaseHintsParameters != defaults.databaseHintsParameters { database["parameterHints"] = databaseHintsParameters }
        if !database.isEmpty { object["database"] = database }
        if copyOnSelect { object["selection"] = ["copy": true] }
        if scrollbackLines != Self.defaultScrollbackLines { object["scrollback"] = ["lines": scrollbackLines] }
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

    /// Whether black text has more contrast on it than white, by WCAG's
    /// contrast ratio. Not `isLight`: on a middle tone black wins earlier.
    public var readsBetterInBlack: Bool {
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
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

/// When an agent is marked as due a `/clear`: once its context fills a
/// share of the window, or once it holds a number of tokens.
public struct ClearMark: Equatable, Sendable {
    /// The share, in percent; zero never marks an agent, whatever the tokens.
    public var percent: Double
    /// The tokens to go by instead of the share; nil goes by the share.
    public var tokens: Int?

    public init(percent: Double, tokens: Int? = nil) {
        self.percent = percent
        self.tokens = tokens
    }

    public func isDue(_ agent: Agent) -> Bool {
        guard percent > 0 else { return false }
        if let tokens {
            guard let held = agent.contextTokens else { return false }
            return held >= tokens
        }
        guard let share = agent.contextPercent else { return false }
        return share >= percent
    }

    /// How far an agent's context has come toward the mark, from 0 to 1.
    /// Nil when the mark is off or the agent's context is not known.
    public func progress(_ agent: Agent) -> Double? {
        guard percent > 0 else { return nil }
        let fill: Double
        if let tokens {
            guard let held = agent.contextTokens else { return nil }
            fill = Double(held) / Double(tokens)
        } else {
            guard let share = agent.contextPercent else { return nil }
            fill = share / percent
        }
        return min(1, max(0, fill))
    }

    /// An agent's context on the scale of its whole window.
    public struct Gauge: Equatable, Sendable {
        /// How much of the window is in use, from 0 to 1.
        public var fill: Double
        /// Where on the window the mark is, from 0 to 1; nil when it is past the end.
        public var mark: Double?
    }

    /// Nil when the mark is off or the agent's context is not known.
    public func gauge(_ agent: Agent) -> Gauge? {
        guard percent > 0 else { return nil }
        func share(_ value: Double) -> Double { min(1, max(0, value)) }
        guard let tokens else {
            return agent.contextPercent.map { Gauge(fill: share($0 / 100), mark: share(percent / 100)) }
        }
        guard let held = agent.contextTokens else { return nil }
        // The share Claude gives is rounded, so a window worked out from it would move the mark about.
        let used = agent.contextPercent ?? 0
        let window = agent.contextWindow.map(Double.init)
            ?? (used > 0 ? Double(held) / used * 100 : Double(TranscriptUsage.defaultWindow))
        guard window > 0 else { return nil }
        let mark = Double(tokens) / window
        return Gauge(fill: share(Double(held) / window), mark: mark <= 1 ? mark : nil)
    }

    /// The gauge of an agent whose context is not known yet: empty, with the
    /// mark where it goes on the window. Nil when the mark is off.
    public func emptyGauge(_ agent: Agent) -> Gauge? {
        guard percent > 0 else { return nil }
        guard let tokens else { return Gauge(fill: 0, mark: min(1, percent / 100)) }
        let window = agent.contextWindow.flatMap { $0 > 0 ? $0 : nil } ?? TranscriptUsage.defaultWindow
        let mark = Double(tokens) / Double(window)
        return Gauge(fill: 0, mark: mark <= 1 ? mark : nil)
    }

    /// The threshold in a few characters, such as `180k` or `80%`.
    public var shortThreshold: String { tokens.map { "\($0 / 1000)k" } ?? "\(Int(percent))%" }

    /// The threshold in words, such as `180k tokens` or `80% full`.
    public var threshold: String {
        tokens.map { "\($0 / 1000)k tokens" } ?? "\(Int(percent))% full"
    }
}

/// The colors of usage toward a `/clear` mark, blended between three.
public struct UsageColors: Equatable, Sendable {
    /// With room to spare.
    public var start: RGB
    /// Halfway to the mark.
    public var middle: RGB
    /// At the mark.
    public var full: RGB

    public init(start: RGB, middle: RGB, full: RGB) {
        self.start = start
        self.middle = middle
        self.full = full
    }

    /// The color at `fill`, from 0 to 1.
    public func at(_ fill: Double) -> RGB {
        let fill = min(1, max(0, fill))
        let (from, to, step) = fill < 0.5 ? (start, middle, fill * 2) : (middle, full, (fill - 0.5) * 2)
        func blend(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Double(a) + (Double(b) - Double(a)) * step).rounded()) }
        return RGB(red: blend(from.red, to.red), green: blend(from.green, to.green), blue: blend(from.blue, to.blue))
    }
}
