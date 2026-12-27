import SwiftUI
import TTYrantKit

/// How the editors of code indent, for each language there is.
struct CodeEditorPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void
    /// The languages listed, in its order.
    var languages = EditorLanguages.standard

    private func indent(of id: String) -> CodeIndent { store.appearance.editorIndent(of: id) }

    /// Changes one language's indent and leaves the others' as they are.
    private func change(_ id: String, _ change: (inout CodeIndent) -> Void) {
        var indent = indent(of: id)
        change(&indent)
        store.edit { $0.setEditorIndent(indent, of: id) }
    }

    /// What a language's picker of tabs or spaces shows and sets.
    func usesSpaces(of id: String) -> Binding<Bool> {
        Binding(get: { indent(of: id).usesSpaces }, set: { value in change(id) { $0.usesSpaces = value } })
    }

    var body: some View {
        SettingsPage(section: .codeEditor) {
            AppearanceProblems(problems: store.problems)

            ForEach(languages.listed, id: \.id) { language in
                Section {
                    Picker("Indent with", selection: usesSpaces(of: language.id)) {
                        Text("Tabs").tag(false)
                        Text("Spaces").tag(true)
                    }
                    CountField(
                        title: "Width", unit: "spaces", value: indent(of: language.id).width, range: CodeIndent.widths
                    ) { value in change(language.id) { $0.width = value } }
                } header: {
                    Text(language.name)
                } footer: {
                    // Once, under the last language.
                    if language.id == languages.listed.last?.id {
                        Text(
                            "The width is how wide a tab looks and how many spaces make one indent. Text that is already there stays as it is."
                        )
                    }
                }
            }

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultCodeEditor)
        }
    }
}
