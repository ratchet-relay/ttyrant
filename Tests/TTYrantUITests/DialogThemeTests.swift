import AppKit
import DatabaseDriver
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

extension SharedThemeTests {
/// The dialogs have the theme's colors, and follow a change while they are open.
@MainActor
@Suite(.serialized) struct DialogThemeTests {
    private func use(_ theme: Theme, isDark: Bool = true) -> Appearance {
        var appearance = Appearance()
        appearance.use(theme)
        appearance.systemIsDark = isDark
        ChromeColors.shared.follow(appearance)
        return appearance
    }

    private func parent(_ appearance: Appearance) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: 0, width: 1000, height: 800), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance.windowAppearance
        return window
    }

    private func picture(of window: NSWindow) throws -> NSBitmapImageRep {
        let view = try #require(window.contentView)
        // A sheet that was just attached may not have its full size yet.
        if window.sheetParent != nil { view.setFrameSize(view.fittingSize) }
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// The color near the lower right corner, where the dialogs draw nothing.
    private func edge(of window: NSWindow) throws -> NSColor {
        let image = try picture(of: window)
        return try #require(image.colorAt(x: image.pixelsWide - 12, y: image.pixelsHigh - 12)?.usingColorSpace(.sRGB),
            "a picture of \(image.pixelsWide) by \(image.pixelsHigh)")
    }

    /// Whether the dialog has the color behind it. Drawing into a picture
    /// shifts a color, so it is held against the same one drawn the same way.
    private func isBehind(_ hex: String, in window: NSWindow) throws -> Bool {
        let plain = NSWindow(
            contentRect: NSRect(x: -4000, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: false)
        plain.isReleasedWhenClosed = false
        plain.appearance = window.effectiveAppearance
        plain.contentView = NSHostingView(rootView: Color(nsColor: try #require(NSColor(hex: hex))).frame(width: 100, height: 100))
        let wanted = try edge(of: plain)
        let color = try edge(of: window)
        return abs(color.redComponent - wanted.redComponent) < 0.02 && abs(color.greenComponent - wanted.greenComponent) < 0.02
            && abs(color.blueComponent - wanted.blueComponent) < 0.02
    }

    private var purple: Theme {
        var theme = Theme.standard
        theme.dark.panelBackground = "#2a2e4e"
        theme.dark.parts[.accent] = "#cba6f7"
        theme.light.panelBackground = "#f3e4d0"
        theme.light.parts[.accent] = "#8839ef"
        return theme
    }

    private func dialogs() -> [(String, AnyView)] {
        let form = ConnectionSheetModel(registry: Drivers.registry, editing: nil, taken: [])
        form.choose(driver: "postgres")
        form.showsProblems = true
        return [
            ("New Connection", AnyView(ConnectionSheet(model: form))),
            ("New Agent", AnyView(NewAgentSheet(model: NewAgentModel(directory: "/no/such/directory")))),
        ]
    }

    /// Those that look like the welcome screen, whatever the theme is.
    @Test(arguments: [true, false]) func choosersAndAboutHaveTheWelcomeBackground(isDark: Bool) throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        let choosing = ConnectionSheetModel(registry: Drivers.registry, editing: nil, taken: [])
        let dialogs = [
            ("Choose Database", AnyView(ConnectionSheet(model: choosing))),
            ("New Macro", AnyView(NewMacroChooser(choose: { _ in }, cancel: {}))),
            ("About TTYrant", AnyView(AboutView())),
        ]
        for (title, view) in dialogs {
            let window = parent(use(purple, isDark: isDark))
            let dialog = try #require(DialogSheet.show(view, titled: title, on: window))
            defer { dialog.close() }
            let sheet = try #require(window.attachedSheet)
            // The gradient's last color, all but reached in the corner.
            #expect(try isBehind("#101114", in: sheet), "\(title)")
        }
    }

    @Test(arguments: [true, false]) func dialogsHaveTheThemesBackground(isDark: Bool) async throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        let theme = purple
        for (title, view) in dialogs() {
            let window = parent(use(theme, isDark: isDark))
            let dialog = try #require(DialogSheet.show(view, titled: title, on: window))
            defer { dialog.close() }
            let sheet = try #require(window.attachedSheet)
            let hex = isDark ? theme.dark.panelBackground : theme.light.panelBackground
            #expect(try isBehind(hex, in: sheet), "\(title)")
            #expect((sheet.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) == isDark, "\(title)")
        }
    }

    @Test func anOpenDialogFollowsTheTheme() async throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        var theme = purple
        let window = parent(use(theme))
        let dialog = try #require(DialogSheet.show(Text("Name").frame(width: 200, height: 100), titled: "Open", on: window))
        defer { dialog.close() }
        let sheet = try #require(window.attachedSheet)
        #expect(try isBehind("#2a2e4e", in: sheet))
        theme.dark.panelBackground = "#4e2a2e"
        _ = use(theme)
        #expect(await waitUntil { (try? isBehind("#4e2a2e", in: sheet)) == true })
    }

    /// Those that make their own window for the sheet.
    @Test func theOtherSheetsHaveTheThemesBackground() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        let appearance = use(purple)
        let table = CatalogObject(kind: .table, name: "orders")
        let driver = try #require(Drivers.registry.driver("postgres"))
        let model = TableChangeModel(change: .drop, table: table, place: "On test", driver: driver)
        let window = TableChangeSheet.window(model)
        window.setContentSize(try #require(window.contentView).fittingSize)
        window.appearance = appearance.windowAppearance
        window.isReleasedWhenClosed = false
        #expect(try isBehind("#2a2e4e", in: window))
    }

    /// The main button is filled with the accent only in the window in use, which a test's never is.
    @Test func theMainButtonHasTheThemesAccent() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        let appearance = use(purple)
        let dialog = Dialog(title: "New", action: "Add", act: {}, cancel: {}) { Text("Name") }
        let window = parent(appearance)
        window.contentView = NSHostingView(rootView: dialog.themedDialog().environment(\.controlActiveState, .key))
        let image = try picture(of: window)
        var filled = 0
        for x in 0..<image.pixelsWide {
            for y in 0..<image.pixelsHigh {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(color.hueComponent - 0.74) < 0.03, color.brightnessComponent > 0.8, color.saturationComponent > 0.2 { filled += 1 }
            }
        }
        #expect(filled > 1000, "\(filled)")
    }

    /// Problems, warnings, the accent and the main button's label, on every theme that comes with the app.
    @Test func whatIsColoredReadsOnEveryTheme() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        for theme in Theme.builtIns {
            for isDark in [true, false] {
                let colors = use(theme, isDark: isDark).colors
                let panel = colors.background(of: .panel)
                for part in [ThemePart.failure, .warning, .success] {
                    let color = try #require(ChromeColors.shared.color(part).rgb)
                    #expect(color.contrast(with: panel) >= 3, "\(theme.name) \(isDark) \(part) \(color.contrast(with: panel))")
                }
                guard let fill = ChromeColors.shared.color(.accent).rgb,
                    let label = NSColor.over(.accent).hex.flatMap(RGB.init(hex:))
                else { continue }
                #expect(fill.contrast(with: panel) >= 3, "\(theme.name) \(isDark)")
                #expect(label.contrast(with: fill) >= 4.5, "\(theme.name) \(isDark)")
            }
        }
    }

    /// An imported theme can have panels of a middle tone, which the theme's own colors are not made for.
    @Test(arguments: ["#13773d", "#224fbc", "#ed5c57", "#808080", "#7f7f7f", "#9a6a20", "#6bc77a"])
    func whatIsColoredReadsOnPanelsOfAMiddleTone(panel: String) throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        var theme = Theme.standard
        theme.dark.panelBackground = panel
        _ = use(theme)
        let behind = try #require(RGB(hex: panel))
        for part in [ThemePart.failure, .warning, .success] {
            let color = try #require(ChromeColors.shared.color(part).rgb)
            #expect(color.contrast(with: behind) >= 3, "\(part) \(color.hex) \(color.contrast(with: behind))")
        }
    }
}
}
