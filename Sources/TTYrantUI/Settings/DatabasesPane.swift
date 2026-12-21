import SwiftUI
import TTYrantKit

/// How query tabs use their database connections, and what the
/// Connections panel lists.
struct DatabasesPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    /// The times offered, in minutes. One set in the file that is not among
    /// them is offered too.
    private static let choices: [Double] = [1, 5, 15, 30, 60, 240, 1440]

    private var minutes: Double { store.appearance.databaseIdleMinutes }

    private var closes: Binding<Bool> {
        Binding(
            get: { minutes > 0 },
            set: { on in store.edit { $0.databaseIdleMinutes = on ? Appearance.defaultDatabaseIdleMinutes : 0 } })
    }

    private var idleTime: Binding<Double> {
        Binding(get: { minutes }, set: { value in store.edit { $0.databaseIdleMinutes = value } })
    }

    private static func label(_ minutes: Double) -> String {
        let measurement =
            minutes >= 60 && minutes.truncatingRemainder(dividingBy: 60) == 0
            ? Measurement(value: minutes / 60, unit: UnitDuration.hours)
            : Measurement(value: minutes, unit: UnitDuration.minutes)
        return measurement.formatted(.measurement(width: .wide, usage: .asProvided))
    }

    var body: some View {
        SettingsPage(section: .databases) {
            AppearanceProblems(problems: store.appearance.problems)

            Section {
                Toggle("Close a connection that sits unused", isOn: closes)
                if minutes > 0 {
                    Picker("After", selection: idleTime) {
                        ForEach(Self.choices, id: \.self) { choice in
                            Text(Self.label(choice)).tag(choice)
                        }
                        if !Self.choices.contains(minutes) {
                            Text(Self.label(minutes)).tag(minutes)
                        }
                    }
                }
            } header: {
                Text("Idle Connections")
            } footer: {
                Text("A query tab opens its connection again when you next run a query. Closing idle ones spares the server.")
            }

            Section {
                RowCountField(
                    title: "Rows when the query has no LIMIT", value: store.appearance.databaseRowLimit, range: Appearance.databaseRowLimitRange
                ) { value in store.edit { $0.databaseRowLimit = value } }
                RowCountField(
                    title: "Most rows, whatever the LIMIT", value: store.appearance.databaseMaxRows, range: Appearance.databaseMaxRowsRange
                ) { value in store.edit { $0.databaseMaxRows = value } }
            } header: {
                Text("Results")
            } footer: {
                Text(
                    "A query that ends in a LIMIT shows as many rows as it asks for, up to the most. Every row shown is held in memory."
                )
            }

            connectionsPanel

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultDatabases)
        }
    }

    private var connectionsPanel: some View {
        Section {
            Toggle("Open the connection's own database", isOn: store.setting(\.connectionsOpenCurrentDatabase))
            Toggle("List system schemas", isOn: store.setting(\.connectionsShowSystemSchemas))
        } header: {
            Text("Connections Panel")
        } footer: {
            Text("Turning a connection on lists its server's databases. System schemas are the server's own, such as pg_catalog.")
        }
    }
}

/// A row count typed in, taken on Return, on leaving the field or on
/// closing the window, and held to `range`: a number past either end
/// becomes that end. Escape puts back what is set.
private struct RowCountField: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    let onChange: (Int) -> Void

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: $draft)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .focused($focused)
                    .onSubmit {
                        commit()
                        focused = false
                    }
                    .onExitCommand {
                        draft = value.formatted()
                        focused = false
                    }
                    .onChange(of: focused) { if !focused { commit() } }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .frame(width: 100)
                    // A box only while editing, so it reads as a field being typed in.
                    .background {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(focused ? Color(nsColor: .textBackgroundColor) : .clear)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(focused ? Color.accentColor : .clear, lineWidth: 2)
                    }
                Text("rows").foregroundStyle(.secondary)
            }
            .help("\(range.lowerBound.formatted()) to \(range.upperBound.formatted()) rows")
        }
        .onAppear { draft = value.formatted() }
        // Leaving the page or closing the window takes what was typed.
        .onDisappear(perform: commit)
        .onChange(of: value) { draft = value.formatted() }
    }

    private func commit() {
        let digits = draft.filter(\.isNumber)
        // Blank or not a number: put back what is set.
        guard !digits.isEmpty else { return draft = value.formatted() }
        let typed = Int(digits) ?? range.upperBound
        let held = min(max(typed, range.lowerBound), range.upperBound)
        draft = held.formatted()
        if held != value { onChange(held) }
    }
}
