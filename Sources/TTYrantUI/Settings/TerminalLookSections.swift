import SwiftUI
import TTYrantKit

/// The terminals' background, font and cursor: on the Terminal page as they
/// are with every theme, and on the Appearance page as the theme in use has
/// them, where a change is that theme's own until it is reset.
struct TerminalLookSections: View {
    let store: AppearanceStore
    let forTheme: Bool

    private var appearance: Appearance { store.appearance }
    private var look: TerminalLook { forTheme ? appearance.terminalLook : appearance.terminalDefaults }

    private func value<Value>(_ setting: TerminalSetting<Value>) -> Binding<Value> {
        Binding(
            get: { look[keyPath: setting.look] },
            set: { value in
                store.edit {
                    if forTheme { $0.setOwn(setting, value) } else { $0.terminalDefaults[keyPath: setting.look] = value }
                }
            })
    }

    private var opacity: Binding<Double> {
        let whole = value(.backgroundOpacity)
        return Binding(get: { whole.wrappedValue }, set: { whole.wrappedValue = ($0 * 100).rounded() / 100 })
    }

    /// A setting's name and control, with a button before the control that
    /// takes back what the theme has of its own.
    private func row<Value>(
        _ title: String, _ setting: TerminalSetting<Value>, canReset: Bool = true, @ViewBuilder control: () -> some View
    ) -> some View {
        SettingRow(title: title) {
            if forTheme, canReset, appearance.themeHasOwn(setting) {
                Button {
                    store.edit { $0.resetOwn(setting) }
                } label: {
                    IconView(.reset)
                }
                .buttonStyle(.borderless)
                .help("Reset to the default on the Terminal page")
                .accessibilityLabel("Reset \(title)")
            }
            control().accessibilityLabel(title)
        }
    }

    /// What a section's footer adds about defaults and a theme's own.
    private var note: String {
        forTheme
            ? "A change here is for this theme only. Reset it to use the default on the Terminal page."
            : "You can override these settings in a theme, on the Appearance page."
    }

    var body: some View {
        let isSolid = look.backgroundOpacity >= 1
        Section {
            row("Opacity", .backgroundOpacity) {
                Slider(value: opacity, in: Appearance.backgroundOpacityRange).accentFill().frame(maxWidth: 220)
                Text("\(Int((look.backgroundOpacity * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            // Nothing shows through a solid background: there is no blur to see or to reset.
            row("Blur what shows through", .backgroundBlur, canReset: !isSolid) {
                Toggle("Blur what shows through", isOn: value(.backgroundBlur)).labelsHidden().disabled(isSolid)
            }
        } header: {
            Text(forTheme ? "Terminal background" : "Default background")
        } footer: {
            Text("Below 100% the desktop and the windows behind show through the terminals. " + note)
        }

        Section {
            row("Font", .fontFamily) {
                FontFamilyPicker(
                    system: "System Monospaced", families: { Appearance.monospacedFamilies }, family: value(.fontFamily)
                )
                .fixedSize()
            }
            row("Size", .fontSize) {
                Stepper("Size", value: value(.fontSize), in: Appearance.fontSizeRange, step: 1).labelsHidden()
                Text("\(look.font.size.formatted()) pt").monospacedDigit()
            }
            row("Draw bold text in a bold font", .fontBold) {
                Toggle("Draw bold text in a bold font", isOn: value(.fontBold)).labelsHidden()
            }
        } header: {
            Text(forTheme ? "Terminal font" : "Default font")
        } footer: {
            Text(note)
        }

        Section {
            row("Shape", .cursorShape) {
                Picker("Shape", selection: value(.cursorShape)) {
                    Text("Block").tag(CursorShape.block)
                    Text("Bordered Box").tag(CursorShape.box)
                    Text("Bar").tag(CursorShape.bar)
                    Text("Underline").tag(CursorShape.underline)
                }
                .labelsHidden()
                .fixedSize()
            }
            row("Style", .cursorBlinks) {
                Picker("Style", selection: value(.cursorBlinks)) {
                    Text("Blinking").tag(true)
                    Text("Solid").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        } header: {
            Text(forTheme ? "Cursor" : "Default cursor")
        } footer: {
            Text("A program can still set its own cursor. " + note)
        }
    }
}
