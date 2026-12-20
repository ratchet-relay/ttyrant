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

    private static let defaultForeground = NSColor(hex: Appearance.defaultForeground) ?? .textColor
    private static let defaultBackground = NSColor(hex: Appearance.defaultBackground) ?? .textBackgroundColor

    private var appearance: Appearance { store.appearance }

    private var bold: Binding<Bool> {
        Binding(get: { appearance.boldFont }, set: { bold in store.edit { $0.boldFont = bold } })
    }

    private var copiesOnSelect: Binding<Bool> {
        Binding(get: { appearance.copyOnSelect }, set: { copies in store.edit { $0.copyOnSelect = copies } })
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

    private func nsColor(_ path: KeyPath<Appearance, String?>, _ fallback: NSColor) -> NSColor {
        appearance[keyPath: path].flatMap(NSColor.init(hex:)) ?? fallback
    }

    private func color(_ path: WritableKeyPath<Appearance, String?>, _ fallback: NSColor) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: nsColor(path, fallback)) },
            set: { picked in
                guard let hex = NSColor(picked).hex else { return }
                store.edit { $0[keyPath: path] = hex }
            })
    }

    var body: some View {
        SettingsPage(section: .shellAppearance) {
            AppearanceProblems(problems: appearance.problems)

            Section {
                Text("ttyrant ~ % echo \"The quick brown fox\"")
                    .font(Font(appearance.font))
                    .foregroundStyle(Color(nsColor: nsColor(\.foreground, Self.defaultForeground)))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        Color(nsColor: nsColor(\.background, Self.defaultBackground)),
                        in: RoundedRectangle(cornerRadius: 6))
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
                Toggle("Copy text as soon as it is selected", isOn: copiesOnSelect)
            } footer: {
                Text("Selecting text in the terminal replaces what is on the clipboard.")
            }

            Section("Colors") {
                ColorPicker("Text", selection: color(\.foreground, Self.defaultForeground), supportsOpacity: false)
                ColorPicker("Background", selection: color(\.background, Self.defaultBackground), supportsOpacity: false)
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
                ColorPicker("Color", selection: color(\.cursor, .selectedControlColor), supportsOpacity: false)
            } header: {
                Text("Cursor")
            } footer: {
                Text("A program can still set its own cursor.")
            }

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultShell)
        }
    }
}
