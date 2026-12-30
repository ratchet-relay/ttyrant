import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

extension SharedThemeTests {
@MainActor
@Suite(.serialized) struct SurfaceColorsTests {
    /// The darkest and the lightest pixel the view draws, from 0, black, to 1.
    private func extremes(of view: NSView) throws -> (dark: Double, light: Double) {
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        var found = (dark: 1.0, light: 0.0)
        for x in 0..<image.pixelsWide {
            for y in 0..<image.pixelsHigh {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.99 else { continue }
                let level = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                found = (min(found.dark, level), max(found.light, level))
            }
        }
        return found
    }

    /// The known limit from issue 488's first pull request: light gray text on
    /// a light terminal background, because the panels beside it are dark.
    @Test func aCenterPaneReadsOnItsOwnBackground() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        for (panels, center, isLight) in [("dark", "#f7f7f5", true), ("light", "#17191d", false)] {
            var appearance = Appearance()
            appearance.systemIsDark = panels == "dark"
            var theme = Theme.standard
            theme.dark.background = center
            theme.light.background = center
            appearance.use(theme)
            ChromeColors.shared.follow(appearance)
            #expect(ChromeColors.shared.isLight != isLight)

            let model = SubagentModel(
                saved: .init(
                    agentPane: "p", agentTitle: "repo",
                    subagent: Agent.Subagent(id: "a", type: "Explore", started: Date(timeIntervalSince1970: 10)),
                    sessionTranscript: nil), store: nil)
            defer { model.stop() }
            let pane = SubagentPane(model: model, appearance: appearance)
            #expect(pane.view.appearance?.name == (isLight ? .aqua : .darkAqua))

            // Never ordered in, so nothing shows on the screen.
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: isLight ? .darkAqua : .aqua)
            window.contentView = pane.view
            pane.view.layoutSubtreeIfNeeded()
            let drawn = try extremes(of: pane.view)
            if isLight {
                #expect(drawn.dark < 0.35, "\(drawn)")
            } else {
                #expect(drawn.light > 0.65, "\(drawn)")
            }
        }
    }

    /// The selected card's grays are not those of the panel, and the other card's are.
    @Test func aSelectedCardHasItsOwnGrays() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        var theme = Theme.standard
        theme.dark.parts[.accent] = "#c6a0f6"
        var appearance = Appearance()
        appearance.systemIsDark = true
        appearance.use(theme)
        ChromeColors.shared.follow(appearance)

        let store = AgentStore()
        store.apply(AgentEvent(paneID: "p", name: "SessionStart"))
        let agent = try #require(store.roster["p"])
        var git = AgentGit(GitStatus(root: "/repo", porcelain: Data()))
        git.branch = "main"
        /// How many pixels of the card have the color of the faint text on a surface.
        func faint(_ surface: ThemeSurface, isCurrent: Bool) throws -> Int {
            let row = AgentRow(
                agent: agent, git: git, isCurrent: isCurrent, dueClear: nil, meter: nil, activityLines: 1, select: {})
            // Large, for strokes wider than their soft edges.
            let renderer = ImageRenderer(content: row.font(.system(size: 40)).frame(width: 500).background(Color(nsColor: appearance.panelColor)))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            let wanted = try #require(ChromeColors.shared.color(.faintText, on: surface).rgb)
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try #require(CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return stride(from: 0, to: bytes.count, by: 4).count { pixel in
                zip(bytes[pixel...], [wanted.red, wanted.green, wanted.blue]).allSatisfy { abs(Int($0) - Int($1)) <= 2 }
            }
        }
        let row = ThemeSurface.row(.activeAgent, isSelected: true)
        #expect(row != .panel)
        #expect(try faint(row, isCurrent: true) > 1000)
        #expect(try faint(.panel, isCurrent: true) < 100)
        #expect(try faint(.panel, isCurrent: false) > 1000)
    }

    @Test func textOnAFillReadsOnIt() {
        defer { ChromeColors.shared.follow(Appearance()) }
        #expect(NSColor.over(.accent) == .white)
        var theme = Theme.standard
        theme.dark.parts[.accent] = "#ffee88"
        theme.light.parts[.accent] = "#ffee88"
        var appearance = Appearance()
        appearance.use(theme)
        ChromeColors.shared.follow(appearance)
        #expect(NSColor.over(.accent) == .black)
        #expect(NSColor.part(.selectedRow).alphaComponent == 0.35)
    }

    /// Panels and terminals that differ in tone: a color moved to read on the panels can vanish on the terminals.
    @Test func whatIsDrawnOffThePanelsHasTheColorForItsPlace() throws {
        defer { ChromeColors.shared.follow(Appearance()) }
        var theme = Theme.standard
        theme.dark.panelBackground = "#8a8a8a"
        theme.dark.background = "#1e1e1e"
        theme.dark.appBorder = "#202020"
        theme.dark.parts[.accent] = "#f2ad42"
        var appearance = Appearance()
        appearance.use(theme)
        appearance.systemIsDark = true
        ChromeColors.shared.follow(appearance)
        #expect(ChromeColors.shared.color(.accent).rgb?.hex != "#f2ad42")

        // The outline of a pane the search found, halfway down its left edge.
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        FoundMark.show(title: "Found", detail: "", on: pane)
        let mark = try #require(pane.subviews.first)
        let image = try #require(mark.bitmapImageRepForCachingDisplay(in: mark.bounds))
        mark.cacheDisplay(in: mark.bounds, to: image)
        let scale = image.pixelsWide / 300
        let line = try #require(image.colorAt(x: 2 * scale, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(line.redComponent > 0.8 && line.blueComponent < 0.5, "\(line)")

        // The flash over what runs.
        let editor = CodeTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        editor.string = "select 1"
        editor.flash(NSRange(location: 0, length: 8))
        let flash = editor.layoutManager?.temporaryAttribute(.backgroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor
        #expect(flash?.withAlphaComponent(1).hex == "#f2ad42")

        // The selected tab is on the border, and the others are on the bar.
        let item = TabBarItem(id: TabID(), title: "Tab", attention: .unread)
        #expect(item.dotColor(isSelected: true)?.hex == "#f2ad42")
        #expect(item.dotColor(isSelected: false)?.hex == ChromeColors.shared.color(.unread).rgb?.hex)
        #expect(item.dotColor(isSelected: false)?.hex != "#f2ad42")
    }
}
}
