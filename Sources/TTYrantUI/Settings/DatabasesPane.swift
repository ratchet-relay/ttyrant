import SwiftUI
import TTYrantKit

/// How query tabs use their database connections.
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
                Text("Connections")
            } footer: {
                Text("A query tab opens its connection again when you next run a query. Closing idle ones spares the server.")
            }

            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultDatabases)
        }
    }
}
