import SwiftUI
import TTYrantKit

/// What the Git panel lists and asks, and how it shows a diff.
struct GitPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    var body: some View {
        SettingsPage(section: .git) {
            AppearanceProblems(problems: appearance.problems)
            git
            diff
            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultGit)
        }
    }

    private var git: some View {
        Section {
            Toggle("List untracked files", isOn: store.setting(\.gitShowsUntracked))
            Toggle("Ask before discarding changes", isOn: store.setting(\.gitConfirmsDiscard))
            Toggle("Check the commit message's line lengths", isOn: store.setting(\.gitMessageGuide))
        } header: {
            Text("Changes")
        } footer: {
            Text("Discarded changes to tracked files can't be undone; untracked files go to the Trash. The check holds the summary to \(Appearance.commitSubjectLength) characters and the body's lines to \(Appearance.commitBodyLength).")
        }
    }

    private var diff: some View {
        Section {
            Picker("Font", selection: store.setting(\.diffFontFamily)) {
                ForEach(Appearance.monospacedFamilies, id: \.self) { name in
                    Text(name).tag(name)
                }
                if !Appearance.monospacedFamilies.contains(appearance.diffFontFamily) {
                    Text("\(appearance.diffFontFamily) (not monospaced or not installed)")
                        .tag(appearance.diffFontFamily)
                }
            }
            LabeledContent("Size") {
                Stepper(value: store.setting(\.diffFontSize), in: Appearance.diffFontSizeRange, step: 1) {
                    Text("\(appearance.diffFontSize.formatted()) pt").monospacedDigit()
                }
            }
            Toggle("Color code by its language", isOn: store.setting(\.diffColorsSyntax))
            Toggle("Wrap long lines", isOn: store.setting(\.diffWraps))
            Toggle("Ignore changes to whitespace", isOn: store.setting(\.diffIgnoresWhitespace))
            LabeledContent("Lines around each change") {
                Stepper(value: store.setting(\.diffContextLines), in: Appearance.diffContextLinesRange) {
                    Text("\(appearance.diffContextLines)").monospacedDigit()
                }
            }
        } header: {
            Text("Diff")
        } footer: {
            Text("Code is colored from the theme. A line that does not wrap runs on, to be scrolled to.")
        }
    }
}
