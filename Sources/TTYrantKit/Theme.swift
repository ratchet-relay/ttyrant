/// A named set of terminal colors: text, background, cursor, selection and
/// the 16 ANSI colors. The config file picks one with `colors.theme`; a color
/// the file gives by itself (`colors.foreground`, `colors.ansi`, ...) wins
/// over it.
public struct Theme: Equatable, Identifiable, Sendable {
    /// The name the config file uses.
    public let id: String
    /// The name the settings window shows.
    public let name: String
    public let foreground: String
    public let background: String
    /// Nil leaves the cursor in the terminal's own color.
    public let cursor: String?
    /// Behind selected text, as the theme's authors publish it for terminals.
    /// Nil makes one from the background.
    public let selection: String?
    /// Black, red, green, yellow, blue, magenta, cyan and white, then the
    /// bright eight.
    public let palette: [String]

    public static func named(_ id: String) -> Theme? { all.first { $0.id == id } }

    /// Whether it is drawn dark on light: the window around it turns light too.
    public var isLight: Bool { RGB(hex: background)?.isLight ?? false }

    /// The light theme used with the system's light mode when nothing else
    /// is picked: Soft, turned over.
    public static let softLight = Theme(
        id: "soft-light", name: "Soft Light",
        foreground: "#2f333a", background: "#f7f7f5", cursor: nil, selection: nil,
        palette: [
            "#2f333a", "#b04f4f", "#4b8650", "#957f28", "#4a6ca8", "#8a5aa2", "#3b8790", "#b9bdc5",
            "#5f6570", "#c46464", "#5c9a61", "#a9933a", "#5e81bd", "#9f70b7", "#4f9ca5", "#e4e6ea",
        ])

    /// What a terminal gets when the file names no theme. Background, text
    /// and cyan were sampled from the terminal the app replaced; the rest is
    /// a soft set made to sit beside them.
    public static let standard = Theme(
        id: "soft", name: "Soft",
        foreground: "#d2d4da", background: "#17191d", cursor: nil, selection: nil,
        palette: [
            "#33373f", "#cf9a9a", "#9bc59d", "#cfc692", "#94aacf", "#bd9fcc", "#8cbdc3", "#d2d4da",
            "#555b66", "#deb0b0", "#b0d6b2", "#ddd5a8", "#abbede", "#ceb5da", "#a5d0d5", "#eceef2",
        ])

    /// The dark ones, then the light. The bars take their shades from the
    /// background (`ChromeShades`), and their text turns over with it.
    public static let all: [Theme] = [
        standard,
        Theme(
            id: "classic", name: "Classic",
            foreground: "#dcdcdc", background: "#15191f", cursor: nil, selection: "#b3d7ff",
            palette: [
                "#14191e", "#b43c2a", "#00c200", "#c7c400", "#2744c7", "#c040be", "#00c5c7", "#c7c7c7",
                "#686868", "#dd7975", "#58e790", "#ece100", "#a7abf2", "#e17ee1", "#60fdff", "#ffffff",
            ]),
        Theme(
            id: "catppuccin-mocha", name: "Catppuccin Mocha",
            foreground: "#cdd6f4", background: "#1e1e2e", cursor: "#f5e0dc", selection: "#585b70",
            palette: [
                "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
                "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8",
            ]),
        Theme(
            id: "dracula", name: "Dracula",
            foreground: "#f8f8f2", background: "#282a36", cursor: nil, selection: "#44475a",
            palette: [
                "#21222c", "#ff5555", "#50fa7b", "#f1fa8c", "#bd93f9", "#ff79c6", "#8be9fd", "#f8f8f2",
                "#6272a4", "#ff6e6e", "#69ff94", "#ffffa5", "#d6acff", "#ff92df", "#a4ffff", "#ffffff",
            ]),
        Theme(
            id: "gruvbox-dark", name: "Gruvbox Dark",
            foreground: "#ebdbb2", background: "#282828", cursor: nil, selection: "#ebdbb2",
            palette: [
                "#282828", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#a89984",
                "#928374", "#fb4934", "#b8bb26", "#fabd2f", "#83a598", "#d3869b", "#8ec07c", "#ebdbb2",
            ]),
        Theme(
            id: "nord", name: "Nord",
            foreground: "#d8dee9", background: "#2e3440", cursor: nil, selection: "#4c566a",
            palette: [
                "#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
                "#4c566a", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4",
            ]),
        Theme(
            id: "solarized-dark", name: "Solarized Dark",
            foreground: "#839496", background: "#002b36", cursor: "#93a1a1", selection: "#073642",
            palette: [
                "#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
                "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3",
            ]),
        Theme(
            id: "tokyo-night", name: "Tokyo Night",
            foreground: "#c0caf5", background: "#1a1b26", cursor: nil, selection: "#283457",
            palette: [
                "#15161e", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
                "#414868", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#c0caf5",
            ]),
        softLight,
        Theme(
            id: "classic-light", name: "Classic Light",
            foreground: "#000000", background: "#ffffff", cursor: nil, selection: "#b3d7ff",
            palette: [
                "#000000", "#b43c2a", "#00a600", "#999900", "#2744c7", "#b200b2", "#00a6b2", "#bfbfbf",
                "#666666", "#e50000", "#00d900", "#b3b300", "#0000ff", "#e500e5", "#00b8c8", "#e5e5e5",
            ]),
        Theme(
            id: "solarized-light", name: "Solarized Light",
            foreground: "#657b83", background: "#fdf6e3", cursor: "#586e75", selection: "#eee8d5",
            palette: [
                "#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
                "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3",
            ]),
    ]
}
