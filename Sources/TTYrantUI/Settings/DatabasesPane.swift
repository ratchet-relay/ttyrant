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
            AppearanceProblems(problems: store.problems)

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
                CountField(
                    title: "Rows when the query has no LIMIT", unit: "rows", value: store.appearance.databaseRowLimit, range: Appearance.databaseRowLimitRange
                ) { value in store.edit { $0.databaseRowLimit = value } }
                CountField(
                    title: "Most rows, whatever the LIMIT", unit: "rows", value: store.appearance.databaseMaxRows, range: Appearance.databaseMaxRowsRange
                ) { value in store.edit { $0.databaseMaxRows = value } }
            } header: {
                Text("Results")
            } footer: {
                Text(
                    "A query that ends in a LIMIT, or has a TOP in SQL Server, shows as many rows as it asks for, up to the most. Every row shown is held in memory."
                )
            }

            queryEditor

            queryPlans

            connectionsPanel

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultDatabases)
        }
    }

    /// One that does nothing without autocomplete shows as off with it, and
    /// has its own value back when that is turned on again.
    private func withAutocomplete(_ setting: WritableKeyPath<Appearance, Bool>) -> Binding<Bool> {
        let own = store.setting(setting)
        return Binding(get: { store.appearance.databaseCompletes && own.wrappedValue }, set: { own.wrappedValue = $0 })
    }

    private var queryEditor: some View {
        Section {
            Toggle("Autocomplete as you type", isOn: store.setting(\.databaseCompletes))
            Group {
                Toggle("Suggest database objects", isOn: withAutocomplete(\.databaseCompletesObjects))
                Toggle("Show parameter hints", isOn: withAutocomplete(\.databaseHintsParameters))
            }
            .disabled(!store.appearance.databaseCompletes)
            CountField(
                title: "Largest file to open", unit: "MB", value: store.appearance.databaseMaxFileMegabytes,
                range: Appearance.databaseMaxFileMegabytesRange
            ) { value in store.edit { $0.databaseMaxFileMegabytes = value } }
        } header: {
            Text("Query Editor")
        } footer: {
            Text(
                "Database objects are schemas, tables, columns and your own functions. Parameter hints show what a function takes while you write a call to it. In more than a million characters of SQL, neither appears by itself."
            )
        }
    }

    private var queryPlans: some View {
        Section {
            Toggle("Show advice on query plans (Experimental)", isOn: store.setting(\.databaseAdvisesOnPlans))
        } header: {
            Text("Query Plans")
        } footer: {
            Text(
                "Explain marks the steps of a plan that could be faster, such as those that lack an index or statistics, and has the SQL for it where there is any. Advice comes from the server's estimates, so check it before you use it. It is never run by itself."
            )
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
