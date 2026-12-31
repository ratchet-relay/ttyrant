import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ThemePartTests {
    private let soft = Theme.standard

    @Test func everyPartIsInAGroupUnderAKeyOfItsOwn() {
        for part in ThemePart.allCases {
            #expect(ThemePart.groups.contains(part.group), "\(part)")
            #expect(!part.key.isEmpty, "\(part)")
            // A color set for the panels only says so in its name.
            if part.group == "window" { #expect(!part.isOfItsBackground || part == .tabBar, "\(part)") }
            if part.group == "panels" { #expect(part.isOfItsBackground, "\(part)") }
        }
    }

    @Test func aThemeThatSetsNoPartsLooksAsItDid() throws {
        let dark = soft.dark
        let shades = ChromeShades(background: try #require(RGB(hex: dark.panelBackground)))
        #expect(dark.color(of: .tabBar) == PartColor(rgb: shades.bar))
        #expect(dark.color(of: .rowHover) == PartColor(rgb: shades.tab))
        #expect(dark.color(of: .selectedRow) == PartColor(rgb: nil, opacity: 0.35))
        #expect(dark.color(of: .activeAgent) == PartColor(rgb: nil, opacity: 0.35))
        #expect(dark.color(of: .keyboardOutline) == PartColor(rgb: nil))
        #expect(dark.color(of: .blocked).rgb?.hex == "#ed5c57")
        #expect(dark.color(of: .done).rgb?.hex == "#6bc77a")
        #expect(dark.color(of: .unread).rgb?.hex == "#f2ad42")
        // Hues made for a dark background are darker on a light one.
        #expect(soft.light.color(of: .unread).rgb?.hex == "#966b29")
    }

    /// Each part set alone changes itself and the parts that follow it, and
    /// nothing else in either half.
    @Test func aPartChangesOnlyItselfAndWhatFollowsIt() {
        let followers: [ThemePart: Set<ThemePart>] = [
            .accent: [.selectedRow, .activeAgent, .keyboardOutline], .selectedRow: [.activeAgent],
            .success: [.done], .failure: [.blocked], .warning: [.unread],
            .card: [.turn, .turnHover, .runningTurn], .turn: [.turnHover, .runningTurn],
        ]
        for part in ThemePart.allCases {
            var theme = soft
            theme.dark.parts[part] = "#123456"
            #expect(theme.dark.color(of: part) == PartColor(rgb: RGB(hex: "#123456")))
            let changed = Set(ThemePart.allCases.filter { theme.dark.color(of: $0) != soft.dark.color(of: $0) })
            #expect(changed == (followers[part] ?? []).union([part]), "\(part)")
            #expect(theme.light == soft.light)
        }
    }

    @Test func partsAreKeptInTheFileAndTheRestAreLeftOut() throws {
        for id in ["soft", "mine"] {
            var theme = soft.copy(id: id, name: id == "mine" ? "Mine" : "Soft")
            theme.dark.parts = [.blocked: "#ff5555", .turnHover: "#202020"]
            theme.light.parts = [.accent: "#123456", .text: "#101010"]
            let data = try #require(theme.encoded())
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let dark = try #require(object["dark"] as? [String: Any])
            #expect(dark["agents"] as? [String: String] == ["blocked": "#ff5555"])
            #expect(dark["turns"] as? [String: String] == ["cardHover": "#202020"])
            #expect(dark["window"] == nil)
            let light = try #require(object["light"] as? [String: Any])
            #expect(light["window"] as? [String: String] == ["accent": "#123456"])
            #expect(light["panels"] as? [String: String] == ["text": "#101010"])
            #expect(ThemeLibrary(files: [id: data]).theme(id) == theme)
        }
    }

    /// Taking a color back leaves its key out of the file, and the file out of
    /// the folder when it was the only change to a built-in theme.
    @Test func aPartTakenBackFollowsItsDefaultAgain() throws {
        for part in ThemePart.allCases {
            var theme = soft
            theme.dark.parts[part] = "#123456"
            #expect(theme.isSet(part, in: \.dark))
            #expect(!theme.isSet(part, in: \.light))
            theme.reset(part, in: \.dark)
            #expect(!theme.isSet(part, in: \.dark))
            #expect(theme == soft)
            #expect(theme.encoded() == nil)
        }
        var own = soft.copy(id: "mine", name: "Mine")
        own.light.parts = [.blocked: "#ff5555", .done: "#55ff55"]
        own.reset(.blocked, in: \.light)
        let data = try #require(own.encoded())
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((object["light"] as? [String: Any])?["agents"] as? [String: String] == ["done": "#55ff55"])
    }

    /// Settings says what a part follows; it must be what really moves it.
    @Test func aPartsSourceIsWhatItFollows() {
        for part in ThemePart.allCases {
            var theme = soft
            switch part.source {
            case .same(let other):
                theme.dark.parts[other] = "#123456"
                #expect(theme.dark.color(of: part) == theme.dark.color(of: other), "\(part)")
            case .shade(let other):
                theme.dark.parts[other] = "#123456"
                #expect(theme.dark.color(of: part) != soft.dark.color(of: part), "\(part)")
                #expect(theme.dark.color(of: part) != theme.dark.color(of: other), "\(part)")
            case .systemAccent: #expect(theme.dark.color(of: part) == PartColor(rgb: nil))
            case nil: #expect(theme.dark.color(of: part).rgb != nil, "\(part)")
            }
        }
    }

    @Test func aSeeThroughColorIsShownAsItLooks() {
        let (black, white) = (RGB(red: 0, green: 0, blue: 0), RGB(red: 255, green: 255, blue: 255))
        #expect(PartColor(rgb: white, opacity: 0.2).solid(on: black, accent: white).hex == "#333333")
        #expect(PartColor(rgb: nil, opacity: 0.2).solid(on: white, accent: black).hex == "#cccccc")
        #expect(PartColor(rgb: nil).solid(on: black, accent: white) == white)
    }

    @Test func aPartWithAMistakeIsNamed() {
        let bad = Data(##"{"dark": {"agents": {"blocked": "red"}, "turns": 3}}"##.utf8)
        let problem = ThemeLibrary(files: ["soft": bad]).problems["soft"]
        #expect(problem?.contains("dark.agents.blocked must be a color") == true)
        #expect(problem?.contains("dark.turns must be an object") == true)
    }

    /// A light terminal on a dark theme gets dark grays there, and the panels keep theirs.
    @Test func eachBackgroundPicksItsOwnGrays() throws {
        for theme in Theme.builtIns {
            for (half, other) in [(theme.dark, theme.light), (theme.light, theme.dark)] {
                var mixed = half
                mixed.background = other.background
                // Set for the panels, so not for the terminals' background.
                mixed.parts[.text] = half.background
                #expect(mixed.color(of: .text).rgb?.hex == half.background)
                for surface in [ThemeSurface.center, .border] {
                    let background = mixed.background(of: surface)
                    for part in [ThemePart.text, .secondaryText] {
                        let rgb = try #require(mixed.color(of: part, on: surface).rgb)
                        #expect(rgb.contrast(with: background) >= 3, "\(theme.id) \(part) \(surface)")
                    }
                    for part in ThemePart.allCases where part.isMark {
                        guard let rgb = mixed.color(of: part, on: surface).rgb else { continue }
                        #expect(rgb.contrast(with: background) >= 3, "\(theme.id) \(part) \(surface)")
                    }
                }
            }
        }
    }

    @Test func aColorThatReadsOnTheTerminalIsLeftAsSet() {
        var colors = soft.dark
        colors.parts[.added] = "#00ff00"
        #expect(colors.color(of: .added, on: .center).rgb?.hex == "#00ff00")
        colors.background = "#ffffff"
        #expect(colors.color(of: .added, on: .center).rgb?.hex != "#00ff00")
        #expect(colors.color(of: .added).rgb?.hex == "#00ff00")
    }

    /// The panels of an imported theme can be of a middle tone, or its colors close to them.
    @Test(arguments: ["#13773d", "#224fbc", "#ed5c57", "#7f7f7f", "#808080", "#9a6a20", "#6bc77a", "#00b000", "#8a8a8a"])
    func whatIsDrawnOnThePanelsReads(panel: String) throws {
        for half in [soft.dark, soft.light] {
            var colors = half
            colors.panelBackground = panel
            colors.parts[.accent] = panel
            for part in ThemePart.allCases where part.isMark {
                let rgb = try #require(colors.drawnColor(of: part).rgb)
                #expect(rgb.contrast(with: colors.background(of: .panel)) >= 3, "\(part) \(rgb.hex)")
            }
            // An agent that failed looks as any failure does.
            #expect(colors.drawnColor(of: .blocked) == colors.drawnColor(of: .failure))
            // Settings has the color as the theme sets it.
            #expect(colors.color(of: .accent).rgb?.hex == panel)
        }
    }

    /// The dots on tabs and in the panels differ only in color, so moving them must keep them apart.
    @Test(arguments: ["#13773d", "#224fbc", "#ed5c57", "#00b000", "#8a8a8a"])
    func statusesStayApartOnAnyBackground(background: String) throws {
        for half in [soft.dark, soft.light] {
            var colors = half
            colors.panelBackground = background
            colors.background = background
            colors.appBorder = background
            for surface in ThemeSurface.allCases {
                let drawn = try [ThemePart.blocked, .done, .unread, .working].map { try #require(colors.drawnColor(of: $0, on: surface).rgb) }
                for (index, one) in drawn.enumerated() {
                    #expect(one.contrast(with: colors.background(of: surface)) >= 3, "\(surface) \(one.hex)")
                    for other in drawn[(index + 1)...] {
                        let apart = [\RGB.red, \.green, \.blue].map { abs(Int(one[keyPath: $0]) - Int(other[keyPath: $0])) }.max() ?? 0
                        #expect(apart >= 20, "\(surface) \(one.hex) \(other.hex)")
                    }
                }
            }
        }
    }

    @Test func theAppsOwnThemesAreDrawnAsTheyAre() {
        for theme in Theme.builtIns {
            for colors in [theme.dark, theme.light] {
                for part in ThemePart.allCases {
                    #expect(colors.drawnColor(of: part) == colors.color(of: part), "\(theme.id) \(part)")
                }
            }
        }
    }

    /// Each theme's selected rows, as they come out with accent colors of macOS
    /// and of a theme's own: pale, strong, and next to the panel's.
    private func selectedRows(_ check: (Theme.Colors, RGB, String) throws -> Void) throws {
        let system = try ["#007aff", "#8c8c8c", "#ffc600", "#f74f9e"].map { try #require(RGB(hex: $0)) }
        for theme in Theme.builtIns {
            for half in [theme.dark, theme.light] {
                let panel = half.background(of: .panel)
                for own in [nil, "#fff4c2", "#c6a0f6", "#ff0000", "#0000ff", panel.hex] {
                    var colors = half
                    if let own { colors.parts[.accent] = own }
                    for accent in own == nil ? system : [panel] {
                        for (part, strength) in [(ThemePart.activeAgent, 1), (.selectedRow, 1), (.selectedRow, 0.6), (.accent, 0.14), (.accent, 0.28)] {
                            var fill = colors.color(of: part)
                            fill.opacity *= strength
                            try check(colors, fill.solid(on: panel, accent: accent), "\(theme.id) \(panel.hex), \(part) \(own ?? accent.hex) \(strength)")
                        }
                    }
                }
                // Fills a theme sets, which can be on the text's side.
                for fill in ["#ffffff", "#000000", "#777777", "#c6a0f6"] {
                    var colors = half
                    colors.parts[.selectedRow] = fill
                    try check(colors, colors.color(of: .activeAgent).solid(on: panel, accent: panel), "\(theme.id) \(panel.hex), fill \(fill)")
                }
            }
        }
    }

    @Test func whatIsOnASelectedRowReads() throws {
        try selectedRows { colors, fill, name in
            func contrast(_ part: ThemePart) throws -> Double {
                try #require(colors.color(of: part, on: .row(fill)).rgb).contrast(with: fill)
            }
            for part in ThemePart.allCases where part.isMark && colors.color(of: part).rgb != nil {
                #expect(try contrast(part) >= 3, "\(name): \(part)")
            }
            // The name first, then the status, then the branch and the time.
            let (text, status, rest) = try (contrast(.text), contrast(.secondaryText), contrast(.faintText))
            #expect(rest >= 3, "\(name)")
            #expect(status > rest * 1.1, "\(name): \(status), \(rest)")
            #expect(text > status * 1.1, "\(name): \(text), \(status)")
            for part in [ThemePart.working, .blocked, .done, .tasks] { #expect(try contrast(part) >= 3.7, "\(name): \(part)") }
        }
    }

    /// What reads already keeps its color, and nothing goes all the way to white.
    @Test func onlyWhatDoesNotReadOnASelectedRowMoves() throws {
        var colors = try #require(Theme.builtIn("catppuccin")).dark
        colors.parts[.accent] = "#c6a0f6"
        colors.panelBackground = "#1e2030"
        let panel = colors.background(of: .panel)
        let row = ThemeSurface.row(colors.color(of: .activeAgent).solid(on: panel, accent: panel))
        for part in [ThemePart.text, .review, .added] { #expect(colors.color(of: part, on: row) == colors.color(of: part), "\(part)") }
        for part in [ThemePart.secondaryText, .faintText, .blocked] {
            let moved = try #require(colors.color(of: part, on: row).rgb)
            #expect(moved != colors.color(of: part).rgb)
            #expect(moved.contrast(with: colors.background(of: row)) < 3.9, "\(part)")
        }
        // Fills are no text.
        for part in ThemePart.allCases where part.contrastOnRow == nil { #expect(colors.color(of: part, on: row) == colors.color(of: part)) }
    }
}
