import AppKit
import PluginHost
import SwiftUI

/// The screen that asks once to connect the accounts TTYrant works with. New
/// users see it, and those who update from a version that did not have it.
///
/// A sheet: it dims the window and takes the keyboard, while the agents in
/// the terminals behind it carry on.
@MainActor
final class Welcome {
    static let seenKey = "hasSeenWelcome"

    var onClose: () -> Void = {}

    private let defaults: UserDefaults
    private let plugins: PluginStore
    private let showAccounts: () -> Void
    private let host: () -> NSWindow?
    private var timer: Timer?
    /// Finds out whether there is anything to offer.
    private var asking: Task<Void, Never>?
    private(set) var window: NSWindow?

    /// `host` gives the window to show it on; nil while another dialog is
    /// open. `showAccounts` opens the Accounts page of Settings.
    init(
        defaults: UserDefaults, plugins: PluginStore, showAccounts: @escaping () -> Void = {},
        host: @escaping () -> NSWindow?
    ) {
        self.defaults = defaults
        self.plugins = plugins
        self.showAccounts = showAccounts
        self.host = host
    }

    var isOpen: Bool { window != nil }

    /// Shows it if it is due, once the launch has settled and no other dialog
    /// is open. A build none of whose plugins can sign anybody in by itself
    /// has nothing to offer: it shows nothing and leaves the screen, unseen,
    /// to a build that can. The plugins are asked, which starts them.
    func start(every interval: TimeInterval = 0.5) {
        guard !defaults.bool(forKey: Self.seenKey), timer == nil, asking == nil, !isOpen else { return }
        asking = Task { [weak self, plugins] in
            let isDue = await plugins.canSignInByButton()
            guard let self else { return }
            asking = nil
            guard isDue, timer == nil, !isOpen else { return }
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
                let isDone = MainActor.assumeIsolated { self?.showIfClear() ?? true }
                if isDone { timer.invalidate() }
            }
            self.timer = timer
            // Not in the common modes: a modal dialog holds it up.
            RunLoop.main.add(timer, forMode: .default)
        }
    }

    private func showIfClear() -> Bool {
        guard let host = host() else { return false }
        timer = nil
        // Before it is on screen, and written out at once: a crash or a
        // forced quit must not bring it back.
        defaults.set(true, forKey: Self.seenKey)
        defaults.synchronize()
        let content = NSHostingController(
            rootView: WelcomeView(plugins: plugins, showAccounts: showAccounts) { [weak self] in self?.close() })
        // Else it leaves room for the title bar, which is hidden.
        content.safeAreaRegions = []
        let window = NSWindow(contentViewController: content)
        window.styleMask = [.titled, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Welcome to TTYrant"
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(WelcomeView.size)
        // Quitting does not have to wait for an answer.
        window.preventsApplicationTerminationWhenModal = false
        self.window = window
        host.beginSheet(window) { [weak self] _ in
            self?.window = nil
            self?.onClose()
        }
        // No button gets the keyboard by itself: this can come up while the user types in a
        // terminal, and Space on a button would start a sign-in. Tab still reaches them.
        window.makeFirstResponder(nil)
        return true
    }

    func close() {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
    }

    /// False when it was closed already.
    func bringForward() -> Bool {
        guard let host = window?.sheetParent else { return false }
        host.makeKeyAndOrderFront(nil)
        return true
    }
}

/// Dark in either appearance, as the disk image's window is
/// (`Tools/draw-dmg-background.swift`): the app's icon, and under it a row for
/// each account a plugin that came with the app offers, by the plugin's own
/// logo, name and words.
struct WelcomeView: View {
    static let size = NSSize(width: 760, height: 464)

    let plugins: PluginStore
    let showAccounts: () -> Void
    let close: () -> Void

    fileprivate static let orange = LinearGradient(
        colors: [Color(hex: 0xffb43a), Color(hex: 0xff8a00)], startPoint: .leading, endPoint: .trailing)
    fileprivate static let quiet = Color(hex: 0xa3a7b0)

    private var offered: [PluginStore.Entry] { plugins.offeredAccounts }
    private var isConnected: Bool { offered.contains { $0.hasReadSecrets && $0.isSignedIn } }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp?.applicationIconImage ?? NSImage()).resizable().frame(width: 84, height: 84)
            Text(isConnected ? "You’re connected" : "Welcome to TTYrant")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.white)
                .padding(.top, 10)
            Text(
                isConnected
                    ? "Your accounts are in Settings, under Accounts."
                    : "Connect your accounts to see your work next to the agents doing it."
            )
            .font(.system(size: 15))
            .foregroundStyle(Self.quiet)
            .padding(.top, 8)

            VStack(spacing: 10) {
                ForEach(offered) { entry in
                    if let account = entry.ownAccount {
                        WelcomeAccountRow(store: plugins, entry: entry, account: account, showAccounts: showAccounts)
                    }
                }
            }
            .padding(.top, 26)

            Spacer(minLength: 0)
            // Return is no shortcut for connecting: this can come up while the user types in a terminal.
            if isConnected {
                Button("Get Started", action: close).buttonStyle(BigButton()).keyboardShortcut(.cancelAction)
            } else {
                Button("Not Now", action: close)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .keyboardShortcut(.cancelAction)
                    .help("You can connect later in Settings, under Accounts.")
            }
        }
        .padding(.top, 34)
        .padding(.bottom, 30)
        .padding(.horizontal, 48)
        .frame(width: Self.size.width, height: Self.size.height)
        .welcomeLook()
        .animation(.easeOut(duration: 0.25), value: isConnected)
    }
}

/// One account on the welcome screen. One with a button connects right here,
/// as the plugin does that by itself in the browser. One that takes typing is
/// set up on the Accounts page, which has the fields for it.
private struct WelcomeAccountRow: View {
    let store: PluginStore
    let entry: PluginStore.Entry
    let account: PluginSettings.Account
    let showAccounts: () -> Void

    /// Whether the user tried to connect here. Trouble with an earlier
    /// sign-in is the Accounts page's to tell.
    @State private var hasTried = false

    private var isSignedIn: Bool { entry.hasReadSecrets && entry.isSignedIn }
    private var isWaiting: Bool { account.button.map { entry.pressed == $0.id } ?? false }

    /// What the plugin says of itself, or of what went wrong here.
    private var line: (text: String, isProblem: Bool)? {
        if isWaiting { return ("Approve TTYrant in your browser…", false) }
        if hasTried, let button = account.button, let problem = entry.pressProblem, problem.button == button.id {
            return (problem.text, true)
        }
        // Who is signed in, once the plugin has said so. Trouble with a sign-in is the Accounts page's to tell.
        if isSignedIn, case .success(let answers) = entry.standing, let said = answers[PluginSettings.accountStatus], !said.isProblem {
            return (said.text, false)
        }
        return entry.supervisor?.plugin.manifest.welcome.map { ($0, false) }
    }

    var body: some View {
        HStack(spacing: 14) {
            PluginLogo(logo: entry.logo, mark: entry.ownMark, size: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                if let line {
                    Text(line.text)
                        .font(.system(size: 12))
                        .foregroundStyle(line.isProblem ? Color(hex: 0xff8f85) : WelcomeView.quiet)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            action
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 520)
        .background(Color(hex: 0x2b2e36).opacity(0.7), in: .rect(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12)) }
        // For one that takes typing, this is what tells whether it is signed in to.
        .task {
            await store.loadSecrets(of: entry)
            if isSignedIn { await store.ask(entry) }
        }
    }

    @ViewBuilder private var action: some View {
        if isSignedIn {
            IconView(.checkmarkCircleFilled, size: 26)
                .foregroundStyle(WelcomeView.orange)
                .accessibilityLabel("Connected")
        } else if isWaiting {
            ProgressView().controlSize(.small)
            Button("Cancel") { store.cancelPress(of: entry) }
        } else if let button = account.button {
            Button("Connect") {
                hasTried = true
                store.press(button, of: entry)
            }
            .buttonStyle(SmallButton())
            .disabled(!entry.accountUse.canSignIn)
            .accessibilityLabel("Connect \(account.name)")
        } else {
            Button("Set Up…", action: showAccounts)
                .buttonStyle(SmallButton())
                .help("Open the Accounts page in Settings")
                .accessibilityLabel("Set up \(account.name)")
        }
    }
}

private struct SmallButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color(hex: 0x17191d))
            .frame(width: 96, height: 30)
            .background(
                LinearGradient(colors: [Color(hex: 0xffb43a), Color(hex: 0xff9a1a)], startPoint: .top, endPoint: .bottom),
                in: .rect(cornerRadius: 8, style: .continuous))
            .brightness(configuration.isPressed ? -0.1 : 0)
            .opacity(isEnabled ? 1 : 0.4)
    }
}

extension View {
    /// The welcome screen's background, with its orange for marks and links.
    /// Dark in either appearance, and the same in every theme.
    func welcomeLook() -> some View {
        background { WelcomeBackground() }
            .environment(\.fillAccent, Color(hex: 0xffa526))
            .environment(\.colorScheme, .dark)
    }
}

/// What is behind the welcome screen, the choosers and About.
private struct WelcomeBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color(hex: 0x2b2e36), location: 0), .init(color: Color(hex: 0x17191d), location: 0.6),
                    .init(color: Color(hex: 0x101114), location: 1),
                ], startPoint: .top, endPoint: .bottom)
            RadialGradient(
                colors: [Color(hex: 0xff9f0a, opacity: 0.16), Color(hex: 0xff9f0a, opacity: 0)],
                center: UnitPoint(x: 0.5, y: 0.47), startRadius: 0, endRadius: 290)
        }
    }
}

private struct BigButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Color(hex: 0x17191d))
            .frame(width: 260, height: 44)
            .background(
                LinearGradient(colors: [Color(hex: 0xffb43a), Color(hex: 0xff9a1a)], startPoint: .top, endPoint: .bottom),
                in: .rect(cornerRadius: 11, style: .continuous))
            .brightness(configuration.isPressed ? -0.1 : 0)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}
