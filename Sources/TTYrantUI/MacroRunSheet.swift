import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// What the dialog that runs a macro holds. What is entered is never saved.
@MainActor
@Observable
final class MacroRunModel {
    let macro: Macro
    /// By argument id; a switch that is on has `MacroArgument.on`.
    var values: [String: String] = [:]
    /// Whether the button runs the command, or only leaves it at the prompt.
    var runsNow = true
    /// Whether to do the same from now on, without the dialog. Offered when it asks for nothing.
    var skipsDialog = false
    private(set) var showsProblems = false
    var colors: SQLColors?
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored var onEdit: () -> Void = {}
    @ObservationIgnored var onRun: (Run) -> Void = { _ in }

    /// What the new tab gets.
    struct Run: Equatable {
        var line: String
        /// Whether to run the command, or leave it at the prompt.
        var runsNow: Bool
        /// The secret values, which the command only names.
        var environment: [String: String]
        /// Whether to do the same from now on, without the dialog.
        var skipsDialog = false
    }

    /// Something the dialog asks for.
    struct Field: Identifiable {
        let id: String
        let name: String
        let isRequired: Bool
        var isSwitch = false
        var isSecret = false
        /// What to say of a value that is read as code, and what that means.
        var code: (title: String, help: String)?
        let problem: (String) -> String?
    }

    let place: MacroQueryPlace?
    let fields: [Field]
    /// Whether its editor runs it as it is written there: the dialog then asks for the values alone.
    let isTrial: Bool

    init(
        macro: Macro, connections: ConnectionStore? = nil, isTrial: Bool = false
    ) {
        self.macro = macro
        self.isTrial = isTrial
        place = macro.query.map { MacroQueryPlace($0, connections) }
        fields = macro.arguments.map { argument in
            Field(
                id: argument.id, name: argument.title, isRequired: argument.isRequired, isSwitch: argument.value == .flag,
                isSecret: argument.value == .secret,
                code: argument.value == .sql
                    ? ("SQL code", "It goes into the query as typed, so now() and 1, 2, 3 work")
                    : argument.value == .shell
                        ? ("Shell code", "It goes into the script as typed, so $HOME, $(date) and *.txt work") : nil,
                problem: argument.problem)
        }
    }

    /// The script, or the query, with the values in it.
    var line: String {
        place?.filled(values) ?? macro.command.filled(values)
    }

    /// A value that cannot be used is said at once; a missing one only after a try to run.
    func problem(_ field: Field) -> String? {
        let value = values[field.id] ?? ""
        return value.isEmpty && !showsProblems ? nil : field.problem(value)
    }

    var placeProblem: String? {
        if let place {
            // The connection can have become another since it was saved.
            return place.problem ?? place.query.arguments.lazy.compactMap(place.problem).first
        }
        return macro.arguments.lazy.compactMap(macro.command.problem).first
    }

    func binding(_ field: Field) -> Binding<String> {
        Binding(get: { self.values[field.id] ?? "" }, set: { self.values[field.id] = $0 })
    }

    func run() {
        showsProblems = true
        guard placeProblem == nil, fields.allSatisfy({ $0.problem(values[$0.id] ?? "") == nil }) else {
            return NSSound.beep()
        }
        onRun(
            Run(
                line: line, runsNow: runsNow,
                environment: macro.query == nil ? macro.command.environment(values) : [:],
                skipsDialog: skipsDialog && macro.asksNothing))
    }

    /// The colors of the line's parts.
    var marks: [(NSRange, NSColor)] {
        guard let colors else { return [] }
        guard let place else {
            return BashText(line).marks.map { ($0.range, colors.color($0.kind)) }
        }
        guard let dialect = place.driver?.dialect else { return [] }
        return SQLTokenizer.tokens(in: line, dialect: dialect).map { ($0.range, colors.color($0.kind)) }
    }

    /// Where a query runs.
    var placeTitle: String? {
        place.map { [$0.connection?.name, $0.query.database, $0.query.schema].compactMap { $0 }.joined(separator: " · ") }
    }
}

struct MacroRunSheet: View {
    @Bindable var model: MacroRunModel
    @FocusState private var focus: String?

    @MainActor
    static func window(_ model: MacroRunModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: MacroRunSheet(model: model)))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.macro.name.isEmpty ? "New Macro" : model.macro.name).font(.headline)
                if let place = model.placeTitle { Text(place).foregroundStyle(.secondary) }
            }

            if !model.fields.isEmpty {
                // Many arguments scroll, and the buttons stay in reach.
                AsTallAsItsContent(upTo: 380) {
                    // Room for the ring around what has the keyboard, which the scroll view would cut off.
                    ScrollView { fields.padding(4) }
                }
                .padding(-4)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(model.place == nil ? "Script" : "Query").font(.callout).foregroundStyle(.secondary)
                AsTallAsItsContent(upTo: 220) { ScrollView { MacroCode(text: model.line, marks: model.marks) } }
            }
            ProblemText(model.placeProblem)

            if !model.isTrial {
                Toggle("Run immediately", isOn: $model.runsNow)
                    .help(
                        model.place == nil
                            ? "When this is off, the command is left at the prompt of a new tab for you to change or run"
                            : "When this is off, the query is put in a new tab for you to change or run")
                if model.macro.asksNothing {
                    Toggle("Don’t show this dialog again", isOn: $model.skipsDialog)
                        .help("Choosing the macro will do the same as now. You can change this in the macro’s editor.")
                }
            }

            HStack {
                if !model.isTrial { Button("Edit this macro") { model.onEdit() } }
                Spacer()
                Button("Cancel") { model.onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(model.isTrial ? "Run" : model.runsNow ? "Run this macro" : "Paste this macro") { model.run() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { focus = model.fields.first { !$0.isSwitch }?.id }
    }

    @ViewBuilder
    private func field(_ argument: MacroRunModel.Field) -> some View {
        if argument.isSecret {
            SecureField("", text: model.binding(argument))
        } else {
            TextField("", text: model.binding(argument))
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.fields) { argument in
                if argument.isSwitch {
                    Toggle(
                        argument.name,
                        isOn: Binding(
                            get: { model.values[argument.id] == MacroArgument.on },
                            set: { model.values[argument.id] = $0 ? MacroArgument.on : nil }))
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(argument.name)
                            if !argument.isRequired { Text("optional").foregroundStyle(.secondary) }
                            Spacer()
                            if let code = argument.code {
                                Text(code.title)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .help(code.help)
                            }
                            if argument.isSecret {
                                Label("Secret", icon: .lock, size: 12)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .help("Kept out of the command and your shell history")
                            }
                        }
                        field(argument)
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled()
                            .focused($focus, equals: argument.id)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background { FieldBox(isFocused: focus == argument.id) }
                            .contentShape(Rectangle())
                            .onTapGesture { focus = argument.id }
                            .accessibilityLabel(argument.isRequired ? argument.name : "\(argument.name), optional")
                        ProblemText(model.problem(argument))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What is around a text field. The system's own can hardly be told from a dark dialog.
private struct FieldBox: View {
    let isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        shape.fill(Color.primary.opacity(0.08))
            .overlay {
                shape.strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(0.28), lineWidth: isFocused ? 2 : 1)
            }
    }
}

/// Gives a scroll view the height of what is in it, up to a limit. On its own
/// it can be of no height at all, which is what a dialog's window makes of it.
private struct AsTallAsItsContent: Layout {
    let limit: CGFloat

    init(upTo limit: CGFloat) { self.limit = limit }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: min(size.height, limit))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A command as it is typed, in full, to read and copy.
struct MacroCode: View {
    let text: String
    let marks: [(NSRange, NSColor)]

    private var colored: AttributedString {
        let line = NSMutableAttributedString(string: text)
        for (range, color) in marks { line.addAttribute(.foregroundColor, value: color, range: range) }
        return (try? AttributedString(line, including: \.appKit)) ?? AttributedString(text)
    }

    var body: some View {
        Text(colored)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }
}
