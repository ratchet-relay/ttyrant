import Foundation

/// How the app looks and acts, from the config file: the theme, which has the
/// colors, and the settings no theme changes. A nil font family is the system
/// font (monospaced for terminals).
///
/// The file is JSON:
/// `{"app": {"font": {"family": "Helvetica Neue", "size": 13}}, "diff": {"font": {"family": "Monaco", "size": 12}}, "font": {"family": "Menlo", "size": 13, "bold": false}, "background": {"opacity": 0.9, "blur": true}, "cursor": {"shape": "bar", "blink": false}, "themes": {"nord": {"font": {"size": 15}, "background": {"blur": false}}}, "colors": {"theme": "nord"}}`
/// `font`, `background` and `cursor` are for every theme; `themes` has what one theme has of its own.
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
    /// The font of the code in a diff, monospaced or not.
    public var diffFontFamily = Appearance.defaultDiffFontFamily
    public var diffFontSize = Appearance.defaultDiffFontSize
    public static let defaultDiffFontFamily = "Monaco"
    public static let defaultDiffFontSize = 12.0
    public static let diffFontSizeRange = 8.0...24.0
    /// Whether a long line in a diff wraps, or runs on to be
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

    /// Groups of the file that this version has no settings in, though an
    /// earlier one had: each as it was found, as JSON, and written back the
    /// same. An earlier version that shares the file still reads them, and
    /// what was in them is carried over to where it belongs now by whoever
    /// knows what that is.
    public private(set) var keptGroups: [String: Data] = [:]
    /// The names of those groups.
    static let keptGroupNames = ["accounts"]

    /// A value in one of the kept groups, as the file has it; nil when it has none.
    public func kept(_ key: String, in group: String) -> Any? {
        guard let data = keptGroups[group], let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object[key]
    }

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
    /// How many compactions of its session mark an agent too, however little
    /// its context holds. Zero goes by the context alone.
    public var agentClearCompactions = Appearance.defaultAgentClearCompactions
    public static let defaultAgentClearCompactions = 2
    public static let agentClearCompactionsRange = 0...10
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
    /// The colors of usage toward the `/clear` mark, from the theme.
    public var agentUsageColors: UsageColors { colors.usage }
    public static let defaultAgentUsageColors = UsageColors(
        start: RGB(red: 0x9a, green: 0xd9, blue: 0xa4), middle: RGB(red: 0xf2, green: 0xdc, blue: 0x8b),
        full: RGB(red: 0xf0, green: 0x9a, blue: 0x9a))
    /// The rule for marking an agent as due a `/clear`.
    public var agentClearMark: ClearMark {
        ClearMark(
            percent: agentClearPercent, tokens: agentClearByTokens ? agentClearTokens : nil,
            compactions: agentClearCompactions)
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
    /// The largest file a query tab opens, in megabytes: all of its text is
    /// in the editor, and in the saved state.
    public var databaseMaxFileMegabytes = Appearance.defaultDatabaseMaxFileMegabytes
    public static let defaultDatabaseMaxFileMegabytes = 10
    public static let databaseMaxFileMegabytesRange = 1...1_000
    /// Whether the query editor helps as a query is typed. Off, it does none
    /// of it, whatever the two below say; they keep their values.
    public var databaseCompletes = true
    /// Whether what it suggests includes what is in the database: schemas,
    /// tables, columns and the user's own functions.
    public var databaseCompletesObjects = true
    /// Whether it shows what a call takes while one is written.
    public var databaseHintsParameters = true
    /// Whether Explain says what could make a query's plan cheaper.
    public var databaseAdvisesOnPlans = false

    /// How the editors of code indent, by the id of the language, for each
    /// one that does not have the standard. An id the app does not know is
    /// kept: its language may come back with a plugin.
    public private(set) var editorIndents: [String: CodeIndent] = [:]

    public func editorIndent(of language: String) -> CodeIndent { editorIndents[language] ?? .standard }

    public mutating func setEditorIndent(_ indent: CodeIndent, of language: String) {
        editorIndents[language] = indent == .standard ? nil : indent
    }

    /// How the terminals look apart from their colors, with every theme
    /// that has nothing of its own in `themeLooks`.
    public var terminalDefaults = TerminalLook()
    /// What the user set for one theme only, by the theme's id. Kept here and
    /// not in the theme's file: a theme is colors, and goes to other people.
    public private(set) var themeLooks: [String: TerminalLookChanges] = [:]
    /// How the terminals look with the theme in use.
    public var terminalLook: TerminalLook { (themeLooks[theme.id] ?? TerminalLookChanges()).applied(to: terminalDefaults) }
    public var terminalFont: TerminalFont { terminalLook.font }
    public var backgroundOpacity: Double { terminalLook.backgroundOpacity }
    public var backgroundBlur: Bool { terminalLook.backgroundBlur }
    public var cursorShape: CursorShape { terminalLook.cursorShape }
    public var cursorBlinks: Bool { terminalLook.cursorBlinks }

    /// Whether the theme in use has its own of a setting: one that differs
    /// from what every theme has. One that is the same is not there to reset.
    public func themeHasOwn<Value>(_ setting: TerminalSetting<Value>) -> Bool {
        guard let own = themeLooks[theme.id]?[keyPath: setting.own] else { return false }
        return own != terminalDefaults[keyPath: setting.look]
    }

    /// Gives the theme in use its own of a setting. Set to what every theme
    /// has, it follows that again.
    public mutating func setOwn<Value>(_ setting: TerminalSetting<Value>, _ value: Value) {
        guard value != terminalDefaults[keyPath: setting.look] else { return resetOwn(setting) }
        themeLooks[theme.id, default: TerminalLookChanges()][keyPath: setting.own] = value
    }

    /// The theme in use follows the setting for every theme again.
    public mutating func resetOwn<Value>(_ setting: TerminalSetting<Value>) {
        guard var own = themeLooks[theme.id] else { return }
        own[keyPath: setting.own] = nil
        themeLooks[theme.id] = own.isEmpty ? nil : own
    }

    /// Forgets what a theme that is gone had of its own.
    public mutating func dropLook(of id: String) { themeLooks[id] = nil }

    /// A copy of a theme starts with what the theme had of its own.
    public mutating func copyLook(of id: String, to other: String) { themeLooks[other] = themeLooks[id] }
    /// Whether text selected in the terminal goes to the clipboard as soon
    /// as the selection is made.
    public var copyOnSelect = false
    /// Lines a terminal keeps above its screen, to scroll back to and to
    /// search. 5,000 take 6 MB in a pane 100 columns wide, 10 in one of 200.
    public var scrollbackLines = Appearance.defaultScrollbackLines
    /// Whether a terminal keeps every line instead. The number above stays,
    /// for when this is turned off again.
    public var scrollbackIsUnlimited = false
    /// How many lines a terminal keeps, or nil for all of them.
    public var scrollbackLimit: Int? { scrollbackIsUnlimited ? nil : scrollbackLines }
    /// Whether what terminals show is saved, to bring it back with them at
    /// the next launch. Off at first: it can have secrets in it.
    public var savesScrollback = false
    /// Whether the config file could not be read at all. The settings are the
    /// defaults then, which is not what the user chose.
    public var fileIsBroken = false
    public static let defaultScrollbackLines = 5_000
    public static let scrollbackLinesRange = 100...100_000
    public static let backgroundOpacityRange = 0.3...1.0

    /// Whether the system is in dark mode, which picks the half of the theme
    /// on show. Not saved: the app sets it.
    public var systemIsDark = true

    /// The theme the file names (`Theme.id`). `theme` is the standard one
    /// while there is none by that name.
    public private(set) var themeID = Theme.standard.id
    /// The theme in use, with the user's changes to it.
    public private(set) var theme = Theme.standard
    /// The half of the theme on show.
    public var colors: Theme.Colors { systemIsDark ? theme.dark : theme.light }

    public var textHex: String { colors.foreground }
    /// Behind the terminals, and the panes in the center that share it.
    public var backgroundHex: String { colors.background }
    /// Nil leaves the cursor in the terminal's own color.
    public var cursorHex: String? { colors.cursor }
    /// Behind selected text. A theme without one gets a shade of the background in use.
    public var selectionHex: String {
        if let selection = colors.selection { return selection }
        guard let background = RGB(hex: backgroundHex) else { return textHex }
        return ChromeShades.selection(on: background).hex
    }
    /// Selected text: black or white, whichever reads better on the selection.
    public var selectionTextHex: String {
        RGB(hex: selectionHex)?.readsBetterInBlack == false ? "#ffffff" : "#000000"
    }
    public var ansiHexes: [String] { colors.palette }
    /// True when the window has to let something show through.
    public var isTranslucent: Bool { backgroundOpacity < 1 }

    /// Shows a theme, whole.
    public mutating func use(_ theme: Theme) {
        themeID = theme.id
        self.theme = theme
    }

    /// Takes the theme the file names from `library`, as it is there now.
    public mutating func takeTheme(from library: ThemeLibrary) {
        theme = library.theme(themeID) ?? .standard
    }

    /// What an older config file had set that a theme holds now, in the
    /// shape of a theme's file, until it is in one.
    public private(set) var carriedOver: Data?

    /// `theme` with what was carried over from an older config file in it.
    public func carryingOver(to theme: Theme) -> Theme {
        guard let carriedOver, let entries = try? JSONSerialization.jsonObject(with: carriedOver) as? [String: Any]
        else { return theme }
        var theme = theme
        if let light = (entries["lightFrom"] as? String).flatMap(Theme.builtIn) { theme.light = light.light }
        // What could not be used was skipped in the older file too.
        var skipped: [String] = []
        theme.change(by: entries, problems: &skipped)
        return theme
    }

    /// Forgets what was carried over, once it is in the theme's own file.
    public mutating func dropCarriedOver() { carriedOver = nil }

    /// Whether the font, the cursor and the background's opacity and blur are
    /// still to be taken from the themes' files: themes held them until
    /// version 3 of the config file.
    public private(set) var takesFromThemes = false

    /// Takes them from the themes' files as they are on disk, by id, written
    /// before themes were colors only, and asks no more. Each theme keeps what
    /// it set as its own, so every theme looks as it did.
    public mutating func take(fromThemeFiles files: [String: Data]) {
        takesFromThemes = false
        for (id, data) in files { take(fromThemeFile: data, of: id) }
    }

    /// The themes whose files could not be read when the rest were taken
    /// from, by id: a slip while typing in one. Each is taken from once it
    /// reads, before the file is saved again without what it set.
    public private(set) var themesToTakeFrom: Set<String> = []

    /// Takes them from one theme's file as it is on disk, or notes that it
    /// is still to be done when the file does not read. Nil is a file that
    /// is gone, with nothing left to take.
    public mutating func take(fromThemeFile data: Data?, of id: String) {
        guard let data else {
            themesToTakeFrom.remove(id)
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            themesToTakeFrom.insert(id)
            return
        }
        themesToTakeFrom.remove(id)
        // A later version has none of them, whatever it says.
        guard object[FileFormat.versionKey] == nil || (object[FileFormat.versionKey] as? Int) == 1 else { return }
        let own = TerminalLookChanges(themeFileVersion1: object)
        if !own.isEmpty { themeLooks[id] = own }
    }

    /// Entries of the file that were skipped, in plain words.
    public private(set) var problems: [String] = []

    public init(json: Data? = nil) {
        guard let json, !json.isEmpty else { return }
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            problems.append("The config file is not a JSON object; using the defaults.")
            fileIsBroken = true
            return
        }
        if let tabs = object["tabs"] as? [String: Any] {
            if let returns = tabs["returnToLastUsed"] as? Bool { closingReturnsToLastTab = returns }
        }
        for name in Self.keptGroupNames {
            guard let group = object[name] as? [String: Any], !group.isEmpty,
                let data = try? JSONSerialization.data(withJSONObject: group, options: [.sortedKeys])
            else { continue }
            keptGroups[name] = data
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
            if let compactions = agents["clearAtCompactions"] as? Int {
                if Self.agentClearCompactionsRange.contains(compactions) {
                    agentClearCompactions = compactions
                } else {
                    problems.append("agents.clearAtCompactions must be between 0 and 10.")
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
            if let megabytes = database["maxFileMegabytes"] as? Int {
                if Self.databaseMaxFileMegabytesRange.contains(megabytes) {
                    databaseMaxFileMegabytes = megabytes
                } else {
                    problems.append("database.maxFileMegabytes must be between 1 and 1000.")
                }
            }
            if let completes = database["autocomplete"] as? Bool { databaseCompletes = completes }
            if let objects = database["autocompleteObjects"] as? Bool { databaseCompletesObjects = objects }
            if let hints = database["parameterHints"] as? Bool { databaseHintsParameters = hints }
            if let advises = database["planAdvice"] as? Bool { databaseAdvisesOnPlans = advises }
        }
        if let editor = object["editor"] as? [String: Any], let languages = editor["languages"] as? [String: Any] {
            for (id, entry) in languages.sorted(by: { $0.key < $1.key }) {
                guard let entry = entry as? [String: Any] else { continue }
                var indent = CodeIndent.standard
                if let written = entry["indent"] {
                    switch written as? String {
                    case "tabs": indent.usesSpaces = false
                    case "spaces": indent.usesSpaces = true
                    default: problems.append("editor.languages.\(id).indent must be \"tabs\" or \"spaces\".")
                    }
                }
                if let width = number("width", in: entry, within: CodeIndent.widths, at: "editor.languages.\(id).width") {
                    indent.width = width
                }
                setEditorIndent(indent, of: id)
            }
        }
        if let selection = object["selection"] as? [String: Any], let copy = selection["copy"] as? Bool {
            copyOnSelect = copy
        }
        if let scrollback = object["scrollback"] as? [String: Any] {
            if let lines = number("lines", in: scrollback, within: Self.scrollbackLinesRange, at: "scrollback.lines") {
                scrollbackLines = lines
            }
            if let unlimited = scrollback["unlimited"] as? Bool { scrollbackIsUnlimited = unlimited }
            if let saves = scrollback["save"] as? Bool { savesScrollback = saves }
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
        terminalDefaults = TerminalLookChanges(object, at: "", problems: &problems).applied(to: TerminalLook())
        if let themes = object["themes"] {
            if let themes = themes as? [String: Any] {
                for (id, entry) in themes.sorted(by: { $0.key < $1.key }) {
                    guard let entry = entry as? [String: Any] else {
                        problems.append("themes.\(id) must be an object.")
                        continue
                    }
                    let own = TerminalLookChanges(entry, at: "themes.\(id).", problems: &problems)
                    if !own.isEmpty { themeLooks[id] = own }
                }
            } else {
                problems.append("themes must be an object, with what each theme has of its own by the theme's name.")
            }
        }
        if object["takeFromTheme"] as? Bool == true { takesFromThemes = true }
        if let ids = object["themesToTakeFrom"] as? [String] { themesToTakeFrom = Set(ids) }
        if let colors = object["colors"] as? [String: Any] {
            if let theme = colors["theme"] {
                if let id = theme as? String, !id.isEmpty {
                    themeID = id
                } else {
                    problems.append("colors.theme must be the name of a theme.")
                }
            }
        }
        if let carried = object["carriedOver"] as? [String: Any], !carried.isEmpty {
            carriedOver = FileFormat.serialized(carried)
        }
        takeTheme(from: ThemeLibrary())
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

    /// These settings with the Terminal page's part put back to the
    /// defaults: how a terminal acts.
    public var withDefaultTerminal: Appearance {
        let defaults = Appearance()
        var copy = self
        copy.copyOnSelect = defaults.copyOnSelect
        copy.scrollbackLines = defaults.scrollbackLines
        copy.scrollbackIsUnlimited = defaults.scrollbackIsUnlimited
        copy.savesScrollback = defaults.savesScrollback
        copy.terminalDefaults = defaults.terminalDefaults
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
        copy.agentClearCompactions = defaults.agentClearCompactions
        copy.agentUsageBar = defaults.agentUsageBar
        copy.agentUsageBorder = defaults.agentUsageBorder
        copy.agentUsageBorderWidth = defaults.agentUsageBorderWidth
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
        copy.databaseMaxFileMegabytes = Self.defaultDatabaseMaxFileMegabytes
        copy.databaseCompletes = defaults.databaseCompletes
        copy.databaseCompletesObjects = defaults.databaseCompletesObjects
        copy.databaseHintsParameters = defaults.databaseHintsParameters
        copy.databaseAdvisesOnPlans = defaults.databaseAdvisesOnPlans
        return copy
    }

    /// These settings with the Code Editor page's part put back to the
    /// defaults, for every language.
    public var withDefaultCodeEditor: Appearance {
        var copy = self
        copy.editorIndents = [:]
        return copy
    }

    public func encoded() -> Data {
        var colors: [String: Any] = [:]
        if themeID != Theme.standard.id { colors["theme"] = themeID }
        var object = terminalDefaults.entries
        let themes = themeLooks.mapValues(\.entries)
        if !themes.isEmpty { object["themes"] = themes }
        if takesFromThemes { object["takeFromTheme"] = true }
        if !themesToTakeFrom.isEmpty { object["themesToTakeFrom"] = themesToTakeFrom.sorted() }
        if let carriedOver { object["carriedOver"] = try? JSONSerialization.jsonObject(with: carriedOver) }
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
        if agentClearCompactions != defaults.agentClearCompactions { agents["clearAtCompactions"] = agentClearCompactions }
        if agentUsageBar != defaults.agentUsageBar { agents["usageBar"] = agentUsageBar }
        if agentUsageBorder != defaults.agentUsageBorder { agents["usageBorder"] = agentUsageBorder }
        if agentUsageBorderWidth != defaults.agentUsageBorderWidth { agents["usageBorderWidth"] = agentUsageBorderWidth }
        if agentActivityLines != defaults.agentActivityLines { agents["activityLines"] = agentActivityLines }
        if agentShowsReviewCount != defaults.agentShowsReviewCount { agents["reviewCount"] = agentShowsReviewCount }
        if agentSubmitsReview != defaults.agentSubmitsReview { agents["submitsReview"] = agentSubmitsReview }
        if agentTellsPullRequestNews != defaults.agentTellsPullRequestNews {
            agents["pullRequestNews"] = agentTellsPullRequestNews
        }
        if !agents.isEmpty { object["agents"] = agents }
        for (name, data) in keptGroups {
            if let group = try? JSONSerialization.jsonObject(with: data) { object[name] = group }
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
        if databaseMaxFileMegabytes != Self.defaultDatabaseMaxFileMegabytes {
            database["maxFileMegabytes"] = databaseMaxFileMegabytes
        }
        if databaseCompletes != defaults.databaseCompletes { database["autocomplete"] = databaseCompletes }
        if databaseCompletesObjects != defaults.databaseCompletesObjects {
            database["autocompleteObjects"] = databaseCompletesObjects
        }
        if databaseHintsParameters != defaults.databaseHintsParameters { database["parameterHints"] = databaseHintsParameters }
        if databaseAdvisesOnPlans != defaults.databaseAdvisesOnPlans { database["planAdvice"] = databaseAdvisesOnPlans }
        if !database.isEmpty { object["database"] = database }
        var languages: [String: Any] = [:]
        for (id, indent) in editorIndents {
            var entry: [String: Any] = [:]
            if indent.usesSpaces != CodeIndent.standard.usesSpaces { entry["indent"] = indent.usesSpaces ? "spaces" : "tabs" }
            if indent.width != CodeIndent.standard.width { entry["width"] = indent.width }
            if !entry.isEmpty { languages[id] = entry }
        }
        if !languages.isEmpty { object["editor"] = ["languages": languages] }
        if copyOnSelect { object["selection"] = ["copy": true] }
        var scrollback: [String: Any] = [:]
        if scrollbackLines != Self.defaultScrollbackLines { scrollback["lines"] = scrollbackLines }
        if scrollbackIsUnlimited { scrollback["unlimited"] = true }
        if savesScrollback { scrollback["save"] = true }
        if !scrollback.isEmpty { object["scrollback"] = scrollback }
        if !colors.isEmpty { object["colors"] = colors }
        let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return (data ?? Data("{}".utf8)) + Data("\n".utf8)
    }
}

/// The cursor's shape, named as the config file names it.
/// The font of the terminals.
public struct TerminalFont: Equatable, Sendable {
    /// Nil is the system's monospaced font.
    public var family: String?
    public var size: Double
    /// Whether text a program marks as bold is drawn in a heavier font.
    public var bold: Bool

    public init(family: String? = nil, size: Double = Appearance.defaultFontSize, bold: Bool = false) {
        self.family = family
        self.size = size
        self.bold = bold
    }
}

/// How a terminal looks apart from its colors.
public struct TerminalLook: Equatable, Sendable {
    public var font = TerminalFont()
    /// How solid the background is, from 1, solid, down: what is behind the
    /// window shows through it. Text stays as it is.
    public var backgroundOpacity = 1.0
    /// Whether what shows through the background is blurred.
    public var backgroundBlur = false
    public var cursorShape = CursorShape.block
    /// Whether the cursor blinks or stays solid. A program can still ask
    /// for its own cursor; this is what it gets otherwise.
    public var cursorBlinks = true

    public init() {}

    /// As the config file has it. The font's size is always there.
    var entries: [String: Any] {
        var object: [String: Any] = ["font": font.entries]
        var background: [String: Any] = [:]
        if backgroundOpacity != 1 { background["opacity"] = (backgroundOpacity * 100).rounded() / 100 }
        if backgroundBlur { background["blur"] = true }
        if !background.isEmpty { object["background"] = background }
        var cursor: [String: Any] = [:]
        if !cursorBlinks { cursor["blink"] = false }
        if cursorShape != .block { cursor["shape"] = cursorShape.rawValue }
        if !cursor.isEmpty { object["cursor"] = cursor }
        return object
    }
}

/// The parts of a terminal's look that were set: in the config file for
/// every theme, or for one theme as its own. Nil is not set.
public struct TerminalLookChanges: Equatable, Sendable {
    /// Set to nil is the system's monospaced font.
    public var fontFamily: String??
    public var fontSize: Double?
    public var fontBold: Bool?
    public var backgroundOpacity: Double?
    public var backgroundBlur: Bool?
    public var cursorShape: CursorShape?
    public var cursorBlinks: Bool?

    public init() {}

    public var isEmpty: Bool { self == TerminalLookChanges() }

    public func applied(to look: TerminalLook) -> TerminalLook {
        var look = look
        if let fontFamily { look.font.family = fontFamily }
        if let fontSize { look.font.size = fontSize }
        if let fontBold { look.font.bold = fontBold }
        if let backgroundOpacity { look.backgroundOpacity = backgroundOpacity }
        if let backgroundBlur { look.backgroundBlur = backgroundBlur }
        if let cursorShape { look.cursorShape = cursorShape }
        if let cursorBlinks { look.cursorBlinks = cursorBlinks }
        return look
    }

    /// Reads `{"font": {"family": "Menlo", "size": 13, "bold": false}, "background": {"opacity": 0.9, "blur": true}, "cursor": {"shape": "bar", "blink": false}}`,
    /// every key optional. A family of `null` is the system's monospaced font.
    /// `path` is where the object is in the file, for the problems.
    init(_ object: [String: Any], at path: String, problems: inout [String]) {
        if let font = object["font"] {
            if let font = font as? [String: Any] {
                if let family = font["family"] as? String, !family.isEmpty {
                    fontFamily = .some(family)
                } else if font["family"] is NSNull {
                    fontFamily = .some(nil)
                }
                if let size = font["size"] {
                    if let size = size as? Double, Appearance.fontSizeRange.contains(size) {
                        fontSize = size
                    } else {
                        problems.append("\(path)font.size must be between 6 and 72.")
                    }
                }
                if let bold = font["bold"] as? Bool { fontBold = bold }
            } else {
                problems.append("\(path)font must be an object.")
            }
        }
        if let background = object["background"] {
            if let background = background as? [String: Any] {
                if let opacity = background["opacity"] {
                    if let opacity = opacity as? Double, Appearance.backgroundOpacityRange.contains(opacity) {
                        backgroundOpacity = opacity
                    } else {
                        problems.append("\(path)background.opacity must be between 0.3 and 1.")
                    }
                }
                if let blur = background["blur"] {
                    if let blur = blur as? Bool { backgroundBlur = blur } else { problems.append("\(path)background.blur must be true or false.") }
                }
            } else {
                problems.append("\(path)background must be an object with opacity and blur.")
            }
        }
        if let cursor = object["cursor"] {
            if let cursor = cursor as? [String: Any] {
                if let blink = cursor["blink"] {
                    if let blink = blink as? Bool { cursorBlinks = blink } else { problems.append("\(path)cursor.blink must be true or false.") }
                }
                if let shape = cursor["shape"] {
                    if let known = (shape as? String).flatMap(CursorShape.init(rawValue:)) {
                        cursorShape = known
                    } else {
                        let names = CursorShape.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
                        problems.append("\(path)cursor.shape must be one of \(names).")
                    }
                }
            } else {
                problems.append("\(path)cursor must be an object with a shape and blink; its color is the theme's.")
            }
        }
    }

    /// What version 1 of a theme's file set besides its colors:
    /// `backgroundOpacity`, `backgroundBlur`, `font` and `cursor`. A font
    /// there was a whole one: what it left out was the default, not another
    /// font's. What is wrong is skipped, as it was then.
    init(themeFileVersion1 object: [String: Any]) {
        var background: [String: Any] = [:]
        background["opacity"] = object["backgroundOpacity"]
        background["blur"] = object["backgroundBlur"]
        var shaped: [String: Any] = ["background": background]
        shaped["cursor"] = object["cursor"] as? [String: Any]
        let font = object["font"] as? [String: Any]
        shaped["font"] = font
        var skipped: [String] = []
        self.init(shaped, at: "", problems: &skipped)
        if font != nil {
            let whole = TerminalFont()
            fontFamily = .some(fontFamily ?? whole.family)
            fontSize = fontSize ?? whole.size
            fontBold = fontBold ?? whole.bold
        }
    }

    /// As the config file has it: only what is set.
    var entries: [String: Any] {
        var object: [String: Any] = [:]
        var font: [String: Any] = [:]
        if let fontFamily { font["family"] = fontFamily ?? NSNull() }
        font["size"] = fontSize
        font["bold"] = fontBold
        if !font.isEmpty { object["font"] = font }
        var background: [String: Any] = [:]
        background["opacity"] = backgroundOpacity.map { ($0 * 100).rounded() / 100 }
        background["blur"] = backgroundBlur
        if !background.isEmpty { object["background"] = background }
        var cursor: [String: Any] = [:]
        cursor["blink"] = cursorBlinks
        cursor["shape"] = cursorShape?.rawValue
        if !cursor.isEmpty { object["cursor"] = cursor }
        return object
    }
}

/// One part of a terminal's look: where it is in the look, and in what a
/// theme has of its own.
public struct TerminalSetting<Value: Equatable & Sendable>: Sendable {
    public let look: WritableKeyPath<TerminalLook, Value> & Sendable
    let own: WritableKeyPath<TerminalLookChanges, Value?> & Sendable
}

extension TerminalSetting where Value == String? {
    public static var fontFamily: Self { Self(look: \.font.family, own: \.fontFamily) }
}

extension TerminalSetting where Value == Double {
    public static var fontSize: Self { Self(look: \.font.size, own: \.fontSize) }
    public static var backgroundOpacity: Self { Self(look: \.backgroundOpacity, own: \.backgroundOpacity) }
}

extension TerminalSetting where Value == Bool {
    public static var fontBold: Self { Self(look: \.font.bold, own: \.fontBold) }
    public static var backgroundBlur: Self { Self(look: \.backgroundBlur, own: \.backgroundBlur) }
    public static var cursorBlinks: Self { Self(look: \.cursorBlinks, own: \.cursorBlinks) }
}

extension TerminalSetting where Value == CursorShape {
    public static var cursorShape: Self { Self(look: \.cursorShape, own: \.cursorShape) }
}

public enum CursorShape: String, CaseIterable, Sendable {
    case block
    /// The outline of a block.
    case box
    case bar
    case underline
}

/// A color as three bytes, written `#rrggbb`.
public struct RGB: Hashable, Sendable {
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
    public var readsBetterInBlack: Bool { (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) }

    /// WCAG's contrast ratio, from 1 (none) to 21.
    public func contrast(with other: RGB) -> Double {
        (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
    }

    /// This color, moved toward `text` as far as it takes to read on `background`,
    /// in one of so many steps.
    public func readable(on background: RGB, toward text: RGB, contrast: Double = 3, steps: Int = 10) -> RGB {
        let blend = UsageColors(start: self, middle: self, full: text)
        for step in 0..<steps {
            let color = blend.at(0.5 + Double(step) / Double(2 * steps))
            if color.contrast(with: background) >= contrast { return color }
        }
        return text
    }

    private var luminance: Double {
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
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
/// share of the window or holds a number of tokens, or once its session was
/// compacted a number of times.
public struct ClearMark: Equatable, Sendable {
    /// The share, in percent; zero never marks an agent, whatever the tokens
    /// and compactions.
    public var percent: Double
    /// The tokens to go by instead of the share; nil goes by the share.
    public var tokens: Int?
    /// The compactions that mark an agent whatever its context holds: each
    /// loses detail. Zero goes by the context alone.
    public var compactions: Int

    public init(percent: Double, tokens: Int? = nil, compactions: Int = 0) {
        self.percent = percent
        self.tokens = tokens
        self.compactions = compactions
    }

    /// Why an agent is due a `/clear`: at least one of these is set.
    public struct Due: Equatable, Sendable {
        /// The threshold its context is past, such as `180k tokens`.
        public var threshold: String?
        /// How many times its session was compacted, when that is enough.
        public var compactions: Int?

        /// In words, such as `the context is past 180k tokens`.
        public var reason: String {
            [
                threshold.map { "the context is past \($0)" },
                compactions.map { "the session was compacted \($0 == 1 ? "once" : "\($0) times")" },
            ].compactMap { $0 }.joined(separator: ", and ")
        }
    }

    /// Nil when the agent is not due a `/clear`, or the mark is off.
    public func due(_ agent: Agent) -> Due? {
        guard percent > 0 else { return nil }
        let isWornOut = compactions > 0 && agent.compactions >= compactions
        let due = Due(threshold: isFull(agent) ? threshold : nil, compactions: isWornOut ? agent.compactions : nil)
        return due == Due() ? nil : due
    }

    /// Whether an agent's context has reached the mark.
    private func isFull(_ agent: Agent) -> Bool {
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
