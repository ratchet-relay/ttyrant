/// The colors of the window's own parts, made from the terminal background
/// so they follow the theme: the tab bar a shade lighter than the
/// background, the selected tab, the frame and the status bar lighter
/// again. With the standard theme's background they come out as the fixed
/// colors the bars had before themes.
public struct ChromeShades: Equatable, Sendable {
    /// The tab bar behind the tabs.
    public let bar: RGB
    /// The selected tab, the strip under the bar, the frame around the
    /// islands and the status bar.
    public let tab: RGB

    /// Whether the background is light: the shades are darker than it then,
    /// and text on them dark.
    public let isLight: Bool

    static let barLift = 0.03
    static let tabLift = 0.13
    static let barDrop = 0.03
    static let tabDrop = 0.09
    static let selectionLift = 0.25
    static let selectionDrop = 0.18

    public init(background: RGB) {
        isLight = background.isLight
        if isLight {
            bar = Self.drop(background, by: Self.barDrop)
            tab = Self.drop(background, by: Self.tabDrop)
        } else {
            bar = Self.lift(background, by: Self.barLift)
            tab = Self.lift(background, by: Self.tabLift)
        }
    }

    /// Behind selected text in a terminal, when the theme has no color for it.
    static func selection(on background: RGB) -> RGB {
        background.isLight ? drop(background, by: selectionDrop) : lift(background, by: selectionLift)
    }

    /// `color` moved `fraction` of the way to black.
    static func drop(_ color: RGB, by fraction: Double) -> RGB {
        func channel(_ value: UInt8) -> UInt8 { UInt8((Double(value) * (1 - fraction)).rounded()) }
        return RGB(red: channel(color.red), green: channel(color.green), blue: channel(color.blue))
    }

    /// `color` moved `fraction` of the way to white.
    static func lift(_ color: RGB, by fraction: Double) -> RGB {
        func channel(_ value: UInt8) -> UInt8 {
            UInt8((Double(value) + (255 - Double(value)) * fraction).rounded())
        }
        return RGB(red: channel(color.red), green: channel(color.green), blue: channel(color.blue))
    }
}
