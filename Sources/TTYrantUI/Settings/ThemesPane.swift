import SwiftUI
import TTYrantKit
import UniformTypeIdentifiers

/// The themes in a list, with what the one in use sets beside it.
struct AppearancePane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void
    /// The extension whose themes the user is asked to pick from.
    @State private var choice: ThemeChoice?

    private var chosen: Theme { store.appearance.theme }

    var body: some View {
        SettingsListPage(section: .appearance, listWidth: 190) {
            SettingsList(
                items: store.library.themes,
                chosen: Binding(get: { chosen.id }, set: { id in store.library.theme(id).map(store.use) }),
                name: \.name, delete: chosen.isBuiltIn ? nil : { store.askToDelete(chosen) }
            ) { theme in
                ThemePicture(colors: store.appearance.systemIsDark ? theme.dark : theme.light)
            } note: { theme, isChosen in
                if let note = theme.note { SettingsListNote(text: note, isChosen: isChosen) }
            }
        } footer: {
            ThemeActions(store: store, importTheme: askToImport).frame(maxWidth: .infinity, alignment: .trailing)
        } details: {
            ThemeDetails(store: store, openFile: openFile)
        }
        .sheet(item: $choice) { choice in
            ThemeChoiceSheet(choice: choice) { themes in
                self.choice = nil
                store.importThemes(themes)
            }
            .themedDialog()
        }
    }

    private func askToImport() {
        let panel = NSOpenPanel()
        panel.message = "Choose a theme from TTYrant, VS Code (.json or .vsix) or iTerm2 (.itermcolors)."
        panel.prompt = "Import"
        panel.allowedContentTypes = ThemeFile.types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let found = try await ThemeFile.read(url)
                let themes = found.compactMap { try? $0.theme.get() }
                if found.count > 1, !themes.isEmpty {
                    choice = ThemeChoice(fileName: url.lastPathComponent, themes: found)
                } else if let theme = try found.first?.theme.get() {
                    store.importThemes([theme])
                }
            } catch {
                let reason = (error as? ThemeImportProblem)?.message ?? error.localizedDescription
                Confirm.tell("“\(url.lastPathComponent)” can’t be imported", detail: reason)
            }
        }
    }
}

extension Theme {
    /// What the list says of it.
    fileprivate var note: String? {
        switch onlyHalf {
        case .dark: "Dark only"
        case .light: "Light only"
        case nil: isBuiltIn ? (isEdited ? "Customized" : nil) : "Yours"
        }
    }
}

extension AppearanceStore {
    fileprivate func askToDelete(_ theme: Theme) {
        guard Confirm.ask(
            "Delete “\(theme.name)”?", detail: "Its file is deleted too. This cannot be undone.", button: "Delete")
        else { return }
        removeTheme(theme.id)
    }

    fileprivate func askToExport(_ theme: Theme) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(theme.name).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try theme.exported().write(to: url, options: .atomic)
        } catch {
            Confirm.tell("“\(theme.name)” could not be exported", detail: error.localizedDescription)
        }
    }

    /// Asks first: every change to the theme goes at once, with those carried
    /// over from an older config file.
    fileprivate func askToRestore(_ theme: Theme) {
        let detail =
            canChangeTheme
            ? "Your changes to its dark and light colors will be lost. This cannot be undone. To keep them, duplicate the theme first."
            : "Its file, \(theme.id).json, is deleted with everything you wrote in it. This cannot be undone."
        guard Confirm.ask("Restore “\(theme.name)” to its default?", detail: detail, button: "Restore Default")
        else { return }
        removeTheme(theme.id)
    }
}

/// Under the list, as Terminal has it: add, delete, and a menu with the rest.
private struct ThemeActions: View {
    let store: AppearanceStore
    let importTheme: () -> Void

    private var chosen: Theme { store.appearance.theme }

    var body: some View {
        HStack(spacing: 0) {
            button(.add, "New theme") { store.newTheme() }
            Divider().frame(height: 14)
            button(.subtract, "Delete theme") { store.askToDelete(chosen) }
                .disabled(chosen.isBuiltIn)
            Divider().frame(height: 14)
            Menu {
                Button("Duplicate Theme") { store.duplicateTheme() }
                Button("Restore Default…") { store.askToRestore(chosen) }
                    .disabled(!chosen.isBuiltIn || (!chosen.isEdited && store.canChangeTheme))
                Divider()
                Button("Import…") { importTheme() }
                Button("Export…") { store.askToExport(chosen) }
            } label: {
                IconView(.settings, size: 14)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .frame(width: 42, height: 24)
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .fixedSize()
    }

    private func button(_ icon: Icon, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            IconView(icon, size: 14).frame(width: 30, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
    }
}

/// A small terminal in a theme's colors.
struct ThemePicture: View {
    let colors: Theme.Colors
    var scale: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5 * scale) {
            line([(2, 8), (7, 13)])
            line([(4, 11), (3, 6), (7, 8)])
            line([(1, 6), (6, 14)])
        }
        .padding(4 * scale)
        .frame(width: 38 * scale, height: 26 * scale, alignment: .topLeading)
        .background(Color(themeHex: colors.background), in: RoundedRectangle(cornerRadius: 3 * scale))
        .padding(1.5 * scale)
        .background(Color(themeHex: colors.appBorder), in: RoundedRectangle(cornerRadius: 4.5 * scale))
        .overlay(RoundedRectangle(cornerRadius: 4.5 * scale).strokeBorder(.primary.opacity(0.15)))
        .accessibilityHidden(true)
    }

    /// Words of a line, each an ANSI color and a width.
    private func line(_ words: [(Int, CGFloat)]) -> some View {
        HStack(spacing: 2 * scale) {
            ForEach(words.indices, id: \.self) { index in
                Capsule().fill(Color(themeHex: colors.palette[words[index].0])).frame(width: words[index].1 * scale, height: 2.5 * scale)
            }
        }
    }
}

/// The colors the theme in use sets, open to change, then what the user
/// gave this theme of its own on top of the Terminal page's settings: the
/// terminals' background, font and cursor.
struct ThemeDetails: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void
    /// Whether what is below the first sections is there yet. It comes right
    /// after them, so that the page opens without waiting for all of it.
    @State private var isWhole = false

    private var appearance: Appearance { store.appearance }
    private var theme: Theme { appearance.theme }

    private var half: WritableKeyPath<Theme, Theme.Colors> { appearance.systemIsDark ? \.dark : \.light }

    /// A section's title, with the half on show when there are two.
    private func title(_ name: String) -> String {
        theme.onlyHalf != nil ? name : appearance.systemIsDark ? "\(name), dark" : "\(name), light"
    }

    /// A well for a color of the half on show.
    private func well(_ title: String, shown: String?, set: @escaping (inout Theme.Colors, String) -> Void) -> ColorWell {
        ColorWell(title: title, hex: shown) { hex in
            store.editTheme { set(&$0[keyPath: half], hex) }
        }
    }

    private func row(_ title: String, shown: String?, set: @escaping (inout Theme.Colors, String) -> Void) -> some View {
        SettingRow(title: title) { well(title, shown: shown, set: set) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                Text("ttyrant ~ % echo \"Hello\"")
                    .font(Font(appearance.font))
                    .foregroundStyle(Color(themeHex: appearance.textHex))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(themeHex: appearance.backgroundHex), in: RoundedRectangle(cornerRadius: 6))
                // The form that scrolls is the page, not this one in it.
                Form {
                    AppearanceProblems(problems: store.problems)
                    Group {
                        if !theme.isBuiltIn {
                            Section {
                                // Its own for each theme, so it never keeps what was typed for another.
                                ThemeNameField(store: store, id: theme.id).id(theme.id)
                            }
                        }
                        if let half = theme.onlyHalf { missingHalf(of: half) }
                        backgrounds
                        terminalColors
                    }
                    .disabled(!store.canChangeTheme)
                    // Its groups open even when the theme cannot be changed.
                    if isWhole { appColors }
                    if isWhole {
                        TerminalLookSections(store: store, forTheme: true)
                        AppearanceFileButtons(store: store, openFile: openFile)
                    }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .scrollContentBackground(.hidden)
                // Out to the text around it: a grouped form has margins of its own.
                .padding(.horizontal, -20)
                .padding(.vertical, -10)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
        .task {
            // Long enough for the first sections to be on screen.
            try? await Task.sleep(for: .milliseconds(50))
            isWhole = true
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            ThemePicture(colors: appearance.colors, scale: 1.6)
            VStack(alignment: .leading, spacing: 3) {
                Text(theme.name).font(.title2.bold())
                Text(!store.canChangeTheme ? "Its file cannot be used" : theme.isEdited ? "Built in, with your changes" : theme.isBuiltIn ? "Built in" : "Your own")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func missingHalf(of half: Theme.Half) -> some View {
        let missing = half == .dark ? "light" : "dark"
        return Section {
            LabeledContent("This theme has only \(half.rawValue) colors, so it looks the same in \(missing) mode.") {
                Button("Add \(missing.capitalized) Colors") { store.editTheme { $0.addMissingHalf() } }
                    .help("Starts with those of \(Theme.standard.name)")
            }
        }
    }

    private var backgrounds: some View {
        Section {
            row("App border", shown: appearance.colors.appBorder) { $0.appBorder = $1 }
            row("Panels", shown: appearance.colors.panelBackground) { $0.panelBackground = $1 }
        } header: {
            Text(title("Backgrounds"))
        }
    }

    private var terminalColors: some View {
        Section {
            row("Background", shown: appearance.backgroundHex) { $0.background = $1 }
            row("Text", shown: appearance.textHex) { $0.foreground = $1 }
            row("Selection", shown: appearance.selectionHex) { $0.selection = $1 }
            row("Cursor", shown: appearance.cursorHex) { $0.cursor = $1 }
            VStack(spacing: 4) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<8, id: \.self) { column in
                            let index = row * 8 + column
                            well(Self.ansiNames[index], shown: appearance.ansiHexes[index]) { $0.palette[index] = $1 }
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        } header: {
            Text(title("Terminal"))
        }
    }

    private var appColors: some View {
        Section {
            ForEach(ThemePart.groups, id: \.self) { group in
                PartGroup(store: store, group: group, half: half)
            }
            CodeGroup(store: store, half: half)
        } header: {
            Text(title("App colors"))
        }
    }

    static let ansiNames: [String] = {
        let names = ["Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"]
        return names + names.map { "Bright \($0.lowercased())" }
    }()
}

/// A group of the app's colors, folded until it is asked for: there are too
/// many to have them all in sight.
struct PartGroup: View {
    let store: AppearanceStore
    let group: String
    let half: WritableKeyPath<Theme, Theme.Colors>
    @State var isOpen = false

    private var theme: Theme { store.appearance.theme }
    private var parts: [ThemePart] { ThemePart.allCases.filter { $0.group == group } }
    private var title: String { Self.title(of: group) }

    static func title(of group: String) -> String { group == "changes" ? "Diff" : group.capitalized }

    /// The three colors of an agent's usage are with the agents' own.
    private var stops: [UsageStop] { group == "agents" ? UsageStop.all : [] }

    /// The color as it looks in a panel. A theme's file has only solid ones.
    private func shown(_ part: ThemePart) -> String {
        let colors = theme[keyPath: half]
        let accent = NSColor.controlAccentColor.hex.flatMap(RGB.init(hex:)) ?? RGB(red: 0, green: 122, blue: 255)
        return colors.color(of: part).solid(on: colors.background(of: .panel), accent: accent).hex
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            // Under the group's name, past the arrow.
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    ForEach(parts, id: \.self) { part in row(part) }
                    ForEach(stops, id: \.title) { stop in row(stop) }
                }
                .disabled(!store.canChangeTheme)
                if group == "panels" {
                    Text("For the side panels and the tab bar. The terminals and the app border make their own from their backgrounds, to stay readable.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 12)
            .padding(.top, 6)
        } label: {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { isOpen.toggle() }
            } label: {
                heading.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var heading: some View {
        let (usage, original) = (theme[keyPath: half].usage, theme.defaultUsage(in: half))
        let changed =
            parts.filter { theme.isSet($0, in: half) }.count
            + stops.filter { usage[keyPath: $0.path] != original[keyPath: $0.path] }.count
        let swatches = parts.map(shown) + stops.map { usage[keyPath: $0.path].hex }
        return HStack(spacing: 8) {
            Text(title)
            if changed > 0 { Text("\(changed) changed").foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                ForEach(swatches.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(themeHex: swatches[index]))
                        .strokeBorder(.primary.opacity(0.2))
                        .frame(width: 13, height: 13)
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func row(_ part: ThemePart) -> some View {
        row(part.title, shown: shown(part), source: part.sourceText, isSet: theme.isSet(part, in: half)) {
            $0.reset(part, in: half)
        } set: {
            $0[keyPath: half].parts[part] = $1.hex
        }
    }

    private func row(_ stop: UsageStop) -> some View {
        let path = half.appending(path: \.usage).appending(path: stop.path)
        let original = theme.defaultUsage(in: half)[keyPath: stop.path]
        return row(stop.title, shown: theme[keyPath: path].hex, source: nil, isSet: theme[keyPath: path] != original) {
            $0[keyPath: path] = original
        } set: {
            $0[keyPath: path] = $1
        }
    }

    private func row(
        _ title: String, shown: String, source: String?, isSet: Bool,
        reset: @escaping (inout Theme) -> Void, set: @escaping (inout Theme, RGB) -> Void
    ) -> some View {
        SettingRow(title: title) {
            if isSet {
                Button {
                    store.editTheme(reset)
                } label: {
                    IconView(.reset)
                }
                .buttonStyle(.borderless)
                .help(source.map { "Reset: \($0)" } ?? "Reset to default")
                .accessibilityLabel("Reset \(title)")
            } else if let source {
                Text(source).foregroundStyle(.secondary)
            }
            ColorWell(title: title, hex: shown) { hex in
                if let rgb = RGB(hex: hex) { store.editTheme { set(&$0, rgb) } }
            }
        }
    }
}

/// The colors and styles of code, in the editors and the diffs, folded like
/// the groups of the app's colors.
struct CodeGroup: View {
    let store: AppearanceStore
    let half: WritableKeyPath<Theme, Theme.Colors>
    @State var isOpen = false

    private var theme: Theme { store.appearance.theme }
    private var colors: Theme.Colors { theme[keyPath: half] }

    private func shippedStyle(_ kind: CodeToken.Kind) -> CodeStyle {
        Theme.builtIn(theme.id)?[keyPath: half].codeStyles[kind] ?? []
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    ForEach(CodeToken.Kind.allCases, id: \.self) { kind in row(kind) }
                }
                .disabled(!store.canChangeTheme)
                Text("For code in the editors and the diffs. A color that is not set follows one of the terminal's colors.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
            .padding(.top, 6)
        } label: {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { isOpen.toggle() }
            } label: {
                heading.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var heading: some View {
        let changed = CodeToken.Kind.allCases.filter {
            theme.isSet($0, in: half) || (colors.codeStyles[$0] ?? []) != shippedStyle($0)
        }.count
        return HStack(spacing: 8) {
            Text("Code")
            if changed > 0 { Text("\(changed) changed").foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                ForEach(CodeToken.Kind.allCases, id: \.self) { kind in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(themeHex: colors.codeColor(of: kind)))
                        .strokeBorder(.primary.opacity(0.2))
                        .frame(width: 13, height: 13)
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func row(_ kind: CodeToken.Kind) -> some View {
        let isSet = theme.isSet(kind, in: half)
        let source = "From \(ThemeDetails.ansiNames[kind.followed])"
        return SettingRow(title: kind.title) {
            if isSet {
                Button {
                    store.editTheme { $0.reset(kind, in: half) }
                } label: {
                    IconView(.reset)
                }
                .buttonStyle(.borderless)
                .help("Reset: \(source)")
                .accessibilityLabel("Reset \(kind.title)")
            } else {
                Text(source).foregroundStyle(.secondary)
            }
            styles(kind)
            ColorWell(title: kind.title, hex: colors.codeColor(of: kind)) { hex in
                if let rgb = RGB(hex: hex) { store.editTheme { $0[keyPath: half].code[kind] = rgb.hex } }
            }
        }
    }

    private func styles(_ kind: CodeToken.Kind) -> some View {
        let style = colors.codeStyles[kind] ?? []
        return Menu(Self.text(of: style)) {
            ForEach(CodeStyle.all, id: \.word) { entry in
                Toggle(
                    entry.word.capitalized,
                    isOn: Binding {
                        style.contains(entry.style)
                    } set: { isOn in
                        var changed = style
                        if isOn { changed.insert(entry.style) } else { changed.remove(entry.style) }
                        store.editTheme { $0[keyPath: half].codeStyles[kind] = changed.isEmpty ? nil : changed }
                    })
            }
        }
        .fixedSize()
        .accessibilityLabel("Style of \(kind.title)")
    }

    static func text(of style: CodeStyle) -> String {
        style.isEmpty ? "Plain" : CodeStyle.all.filter { style.contains($0.style) }.map { $0.word.capitalized }.joined(separator: ", ")
    }
}

extension CodeToken.Kind {
    var title: String {
        switch self {
        case .keyword: "Keyword"
        case .typeName: "Type"
        case .string: "String"
        case .number: "Number"
        case .comment: "Comment"
        case .quotedName: "Quoted name"
        case .parameter: "Parameter"
        case .variable: "Variable"
        case .command: "Function or command"
        case .option: "Option"
        }
    }
}

/// The three colors an agent's usage goes through on its way to the mark.
/// Not `ThemePart`s, as the color between them is a blend.
struct UsageStop {
    let title: String
    let path: WritableKeyPath<UsageColors, RGB>

    @MainActor static let all = [
        UsageStop(title: "Usage with room", path: \.start),
        UsageStop(title: "Usage halfway", path: \.middle),
        UsageStop(title: "Usage at the mark", path: \.full),
    ]
}

extension ThemePart {
    /// What Settings calls it.
    var title: String {
        switch self {
        case .accent: "Accent"
        case .tabBar: "Tab bar"
        case .selectedRow: "Selected row"
        case .keyboardOutline: "Focus outline"
        case .success: "Success"
        case .failure: "Failure"
        case .warning: "Warning"
        case .text: "Text"
        case .secondaryText: "Secondary text"
        case .faintText: "Faint text"
        case .rowHover: "Row under the pointer"
        case .card: "Card"
        case .separator: "Lines and borders"
        case .activeAgent: "Active agent"
        case .working: "Working"
        case .blocked: "Blocked"
        case .done: "Done"
        case .tasks: "Background tasks"
        case .unread: "Unread"
        case .turn: "Turn"
        case .turnHover: "Turn under the pointer"
        case .runningTurn: "Running turn"
        case .review: "Waiting for review"
        case .added: "Added"
        case .deleted: "Deleted"
        case .modified: "Modified"
        case .renamed: "Renamed"
        case .hunk: "Hunk header"
        case .merged: "Merged pull request"
        }
    }

    /// What it follows when it is not set.
    var sourceText: String? {
        switch source {
        case .systemAccent: "Same as macOS"
        case .same(let other): "Same as \(other.title)"
        case .shade(let other): "From \(other.title)"
        case nil: nil
        }
    }
}

/// A name with a control of AppKit's beside it, in line with its middle:
/// `LabeledContent` puts the name too high, as such a control has no baseline.
struct SettingRow<Control: View>: View {
    let title: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer(minLength: 8)
            control
        }
    }
}

/// The name of a theme of the user's own, saved on Return and on leaving it.
private struct ThemeNameField: View {
    let store: AppearanceStore
    /// Not the theme in use: that has already changed when a name left in
    /// the field is saved.
    let id: String
    @State private var name = ""

    var body: some View {
        TextField("Name", text: $name)
            .onSubmit(save)
            .onAppear { name = store.library.theme(id)?.name ?? "" }
            .onDisappear(perform: save)
    }

    private func save() {
        let typed = name.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { store.renameTheme(id, to: typed) }
    }
}

extension Color {
    /// A theme's color, `#rrggbb`.
    init(themeHex hex: String) { self.init(nsColor: NSColor(hex: hex) ?? .gray) }
}
