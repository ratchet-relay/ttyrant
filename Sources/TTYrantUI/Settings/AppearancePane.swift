import SwiftUI
import TTYrantKit

/// What the config file had that could not be used.
struct AppearanceProblems: View {
    let problems: [String]

    var body: some View {
        if !problems.isEmpty {
            Section("Skipped Entries in the File") {
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            }
        }
    }
}

/// The last row of both appearance pages.
struct AppearanceFileButtons: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void
    /// The settings with this page's part put back to the defaults.
    let defaults: (Appearance) -> Appearance

    var body: some View {
        Section {
            HStack {
                Button("Open Config File") {
                    store.ensureFileExists()
                    openFile(AppearanceStore.fileURL)
                }
                Spacer()
                Button("Restore Defaults") { store.edit { $0 = defaults($0) } }
                    .disabled(store.appearance == defaults(store.appearance))
            }
        }
    }
}

/// The look of the app's own text.
struct AppAppearancePane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    private var family: Binding<String?> {
        Binding(get: { appearance.appFontFamily }, set: { family in store.edit { $0.appFontFamily = family } })
    }

    private var size: Binding<Double> {
        Binding(get: { appearance.appFontSize }, set: { size in store.edit { $0.appFontSize = size } })
    }

    private var diffFamily: Binding<String> {
        Binding(get: { appearance.diffFontFamily }, set: { family in store.edit { $0.diffFontFamily = family } })
    }

    private var diffSize: Binding<Double> {
        Binding(get: { appearance.diffFontSize }, set: { size in store.edit { $0.diffFontSize = size } })
    }

    var body: some View {
        SettingsPage(section: .appAppearance) {
            AppearanceProblems(problems: appearance.problems)

            Section("Font") {
                Picker("Font", selection: family) {
                    Text("System").tag(String?.none)
                    Divider()
                    ForEach(Appearance.allFamilies, id: \.self) { name in
                        Text(name).tag(String?.some(name))
                    }
                    if let current = appearance.appFontFamily, !Appearance.allFamilies.contains(current) {
                        Text("\(current) (not installed)").tag(String?.some(current))
                    }
                }
                LabeledContent("Size") {
                    Stepper(value: size, in: Appearance.appFontSizeRange, step: 1) {
                        Text("\(appearance.appFontSize.formatted()) pt").monospacedDigit()
                    }
                }
            }

            Section {
                Picker("Font", selection: diffFamily) {
                    ForEach(Appearance.monospacedFamilies, id: \.self) { name in
                        Text(name).tag(name)
                    }
                    if !Appearance.monospacedFamilies.contains(appearance.diffFontFamily) {
                        Text("\(appearance.diffFontFamily) (not monospaced or not installed)")
                            .tag(appearance.diffFontFamily)
                    }
                }
                LabeledContent("Size") {
                    Stepper(value: diffSize, in: Appearance.diffFontSizeRange, step: 1) {
                        Text("\(appearance.diffFontSize.formatted()) pt").monospacedDigit()
                    }
                }
            } header: {
                Text("Diff Panel")
            } footer: {
                Text("Code in a language the app knows is colored from the terminal's theme.")
            }

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultApp)
        }
    }
}

/// What the Agents panel says about a session.
struct AgentsPane: View {
    let store: AppearanceStore

    private var percent: Double { store.appearance.agentClearPercent }

    private var marks: Binding<Bool> {
        Binding(
            get: { percent > 0 },
            set: { on in store.edit { $0.agentClearPercent = on ? Appearance.defaultAgentClearPercent : 0 } })
    }

    private var threshold: Binding<Double> {
        Binding(get: { percent }, set: { value in store.edit { $0.agentClearPercent = value } })
    }

    var body: some View {
        SettingsPage(section: .agents) {
            AppearanceProblems(problems: store.appearance.problems)

            Section {
                Toggle("Mark an agent that is due a /clear", isOn: marks)
                if percent > 0 {
                    LabeledContent("When its context is") {
                        Stepper(value: threshold, in: Appearance.agentClearPercentRange, step: 5) {
                            Text("\(Int(percent))% full").monospacedDigit()
                        }
                    }
                }
            } header: {
                Text("Context")
            } footer: {
                Text("A session near the end of its context works worse and costs more. The mark is a hint; nothing is cleared for you.")
            }
        }
    }
}

/// The look of the terminals.
struct AppearancePane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    private var bold: Binding<Bool> {
        Binding(get: { appearance.boldFont }, set: { bold in store.edit { $0.boldFont = bold } })
    }

    private var blinks: Binding<Bool> {
        Binding(get: { appearance.cursorBlinks }, set: { blinks in store.edit { $0.cursorBlinks = blinks } })
    }

    private var shape: Binding<CursorShape> {
        Binding(get: { appearance.cursorShape }, set: { shape in store.edit { $0.cursorShape = shape } })
    }

    private var family: Binding<String?> {
        Binding(get: { appearance.fontFamily }, set: { family in store.edit { $0.fontFamily = family } })
    }

    private var size: Binding<Double> {
        Binding(get: { appearance.fontSize }, set: { size in store.edit { $0.fontSize = size } })
    }

    private var opacity: Binding<Double> {
        Binding(
            get: { appearance.backgroundOpacity },
            set: { opacity in store.edit { $0.backgroundOpacity = (opacity * 100).rounded() / 100 } })
    }

    private var blurs: Binding<Bool> {
        Binding(get: { appearance.backgroundBlur }, set: { blurs in store.edit { $0.backgroundBlur = blurs } })
    }

    private var theme: Binding<String> {
        Binding(
            get: { appearance.chosenTheme.id },
            set: { id in
                guard let theme = Theme.named(id) else { return }
                store.use(theme)
            })
    }

    private var lightTheme: Binding<String> {
        Binding(
            get: { appearance.lightTheme.id },
            set: { id in
                guard let theme = Theme.named(id) else { return }
                store.useLight(theme)
            })
    }

    private var matchesSystem: Binding<Bool> {
        Binding(get: { appearance.matchesSystem }, set: { match in store.edit { $0.matchesSystem = match } })
    }

    private func swiftColor(_ hex: String?, else fallback: NSColor = .gray) -> Color {
        Color(nsColor: hex.flatMap(NSColor.init(hex:)) ?? fallback)
    }

    /// A color well showing `shown`, the color in use, and writing what is
    /// picked to the file's own color at `path`.
    private func color(
        _ path: WritableKeyPath<Appearance, String?>, shown: String?, else fallback: NSColor = .gray
    ) -> Binding<Color> {
        Binding(
            get: { swiftColor(shown, else: fallback) },
            set: { picked in
                // The well reports its color back as it opens; that is not a choice.
                guard let hex = NSColor(picked).hex, hex != shown else { return }
                store.edit { $0[keyPath: path] = hex }
            })
    }

    /// The 16 ANSI colors in two rows: the normal eight over the bright eight.
    private var paletteSwatches: some View {
        let colors = appearance.ansiHexes
        return VStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0..<8, id: \.self) { column in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(swiftColor(colors[row * 8 + column]))
                            // A theme's black is often its background.
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.white.opacity(0.12)))
                            .frame(height: 16)
                    }
                }
            }
        }
        .padding(6)
        .background(swiftColor(appearance.backgroundHex), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("The theme's 16 colors")
    }

    var body: some View {
        SettingsPage(section: .shellAppearance) {
            AppearanceProblems(problems: appearance.problems)

            Section {
                Text("ttyrant ~ % echo \"The quick brown fox\"")
                    .font(Font(appearance.font))
                    .foregroundStyle(swiftColor(appearance.textHex))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(swiftColor(appearance.backgroundHex), in: RoundedRectangle(cornerRadius: 6))
            }

            Section("Font") {
                Picker("Font", selection: family) {
                    Text("System Monospaced").tag(String?.none)
                    Divider()
                    ForEach(Appearance.monospacedFamilies, id: \.self) { name in
                        Text(name).tag(String?.some(name))
                    }
                    if let current = appearance.fontFamily, !Appearance.monospacedFamilies.contains(current) {
                        Text("\(current) (not installed)").tag(String?.some(current))
                    }
                }
                LabeledContent("Size") {
                    Stepper(value: size, in: Appearance.fontSizeRange, step: 1) {
                        Text("\(appearance.fontSize.formatted()) pt").monospacedDigit()
                    }
                }
            }

            Section {
                Toggle("Draw bold text in a bold font", isOn: bold)
            } footer: {
                Text("When off, text that programs mark as bold looks like the rest.")
            }

            Section {
                Toggle("Match the system's light and dark mode", isOn: matchesSystem)
                if appearance.matchesSystem {
                    Picker("Dark", selection: theme) {
                        ForEach(Theme.all.filter { !$0.isLight }) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                    Picker("Light", selection: lightTheme) {
                        ForEach(Theme.all.filter(\.isLight)) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                } else {
                    Picker("Theme", selection: theme) {
                        ForEach(Theme.all) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                }
                paletteSwatches
                Group {
                    ColorPicker("Text", selection: color(\.foreground, shown: appearance.textHex), supportsOpacity: false)
                    ColorPicker(
                        "Background", selection: color(\.background, shown: appearance.backgroundHex),
                        supportsOpacity: false)
                }
                .disabled(!appearance.usesOwnColors)
                if appearance.overridesThemeColors {
                    if appearance.usesOwnColors {
                        LabeledContent("Some colors are your own, not the theme's") {
                            Button("Use the Theme's") { store.use(appearance.theme) }
                        }
                    } else {
                        LabeledContent("Your own colors are kept for dark themes", value: "")
                    }
                }
                if store.colorsSetAside != nil {
                    LabeledContent("Your own colors were set aside") {
                        Button("Put Mine Back") { store.putOwnColorsBack() }
                    }
                }
            } header: {
                Text("Colors")
            } footer: {
                Text("Picking a dark theme replaces the text, background and cursor colors with its own; yours can be put back until the app quits. Your own colors are not used with a light theme.")
            }

            Section {
                LabeledContent("Opacity") {
                    HStack {
                        Slider(value: opacity, in: Appearance.backgroundOpacityRange)
                        Text("\(Int((appearance.backgroundOpacity * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                Toggle("Blur what shows through", isOn: blurs)
                    .disabled(!appearance.isTranslucent)
            } header: {
                Text("Background")
            } footer: {
                Text("Below 100% the desktop and the windows behind show through the terminals. Text, and colors a program paints behind text, stay solid.")
            }

            Section {
                Picker("Shape", selection: shape) {
                    Text("Block").tag(CursorShape.block)
                    Text("Bordered Box").tag(CursorShape.box)
                    Text("Bar").tag(CursorShape.bar)
                    Text("Underline").tag(CursorShape.underline)
                }
                Picker("Style", selection: blinks) {
                    Text("Blinking").tag(true)
                    Text("Solid").tag(false)
                }
                .pickerStyle(.segmented)
                ColorPicker(
                    "Color", selection: color(\.cursor, shown: appearance.cursorHex, else: .selectedControlColor),
                    supportsOpacity: false)
            } header: {
                Text("Cursor")
            } footer: {
                Text("A program can still set its own cursor.")
            }

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultShell)
        }
    }
}
