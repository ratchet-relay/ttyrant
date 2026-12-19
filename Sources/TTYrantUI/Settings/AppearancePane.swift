import SwiftUI
import TTYrantKit

struct AppearancePane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private static let defaultForeground = NSColor(hex: Appearance.defaultForeground) ?? .textColor
    private static let defaultBackground = NSColor(hex: Appearance.defaultBackground) ?? .textBackgroundColor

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
        SettingsPage(section: .appearance) {
            if !appearance.problems.isEmpty {
                Section("Skipped Entries in the File") {
                    ForEach(appearance.problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
            }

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
                Text("When off, text that programs mark as bold looks like the rest. This applies to new output.")
            }

            Section("Colors") {
                ColorPicker("Text", selection: color(\.foreground, Self.defaultForeground), supportsOpacity: false)
                ColorPicker("Background", selection: color(\.background, Self.defaultBackground), supportsOpacity: false)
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
                Text("A program can still set its own cursor. A terminal that is already open keeps the old one for programs that reset it.")
            }

            Section {
                HStack {
                    Button("Open Config File") {
                        store.ensureFileExists()
                        openFile(AppearanceStore.fileURL)
                    }
                    Spacer()
                    Button("Restore Defaults") { store.edit { $0 = Appearance() } }
                        .disabled(appearance == Appearance())
                }
            }
        }
    }
}
