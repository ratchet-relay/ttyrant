import SwiftUI

/// Every account TTYrant can use, and the only place to sign in to one. Each
/// is a plugin's own, drawn from what the plugin says of it.
struct AccountsPane: View {
    let plugins: PluginStore

    var body: some View {
        SettingsPage(section: .accounts) {
            ForEach(plugins.entries) { entry in
                if let account = entry.ownAccount {
                    PluginAccountSection(store: plugins, entry: entry, account: account)
                }
            }
        }
    }
}
