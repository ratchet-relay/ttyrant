import Accounts
import AppKit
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
    private let accounts: AccountStore
    private let agents: AgentStore
    private let host: () -> NSWindow?
    private var timer: Timer?
    private(set) var window: NSWindow?

    /// `host` gives the window to show it on; nil while another dialog is open.
    init(defaults: UserDefaults, accounts: AccountStore, agents: AgentStore, host: @escaping () -> NSWindow?) {
        self.defaults = defaults
        self.accounts = accounts
        self.agents = agents
        self.host = host
    }

    var isOpen: Bool { window != nil }

    /// A build that can sign in to nothing has nothing to offer, and leaves
    /// the screen to one that can.
    private var isDue: Bool { !defaults.bool(forKey: Self.seenKey) && accounts.canSignIn }

    /// Shows it if it is due, once the launch has settled and no other dialog is open.
    func start(every interval: TimeInterval = 0.5) {
        guard isDue, timer == nil, !isOpen else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            let isDone = MainActor.assumeIsolated { self?.showIfClear() ?? true }
            if isDone { timer.invalidate() }
        }
        self.timer = timer
        // Not in the common modes: a modal dialog holds it up.
        RunLoop.main.add(timer, forMode: .default)
    }

    private func showIfClear() -> Bool {
        guard let host = host() else { return false }
        timer = nil
        // Before it is on screen, and written out at once: a crash or a
        // forced quit must not bring it back.
        defaults.set(true, forKey: Self.seenKey)
        defaults.synchronize()
        let content = NSHostingController(
            rootView: WelcomeView(accounts: accounts, agents: agents) { [weak self] in self?.close() })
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

/// Drawn after the disk image's window (`Tools/draw-dmg-background.swift`):
/// the app, an arrow, and what it goes to. Dark in either appearance, as that is.
struct WelcomeView: View {
    static let size = NSSize(width: 760, height: 540)

    let accounts: AccountStore
    let agents: AgentStore
    let close: () -> Void

    @State private var reach = GitHubApp.Reach.allRepositories
    /// Whether the user tried to connect here. Trouble with an earlier
    /// sign-in is the Accounts page's to tell.
    @State private var hasTried = false

    private static let orange = LinearGradient(
        colors: [Color(hex: 0xffb43a), Color(hex: 0xff8a00)], startPoint: .leading, endPoint: .trailing)
    private static let quiet = Color(hex: 0xa3a7b0)

    private var login: String? {
        if case .signedIn(let login, _) = accounts.gitHub { login } else { nil }
    }
    private var isWaiting: Bool { accounts.work == .signingIn }

    /// What went wrong, without what only a developer can use.
    static func explanation(of failure: AccountError) -> String {
        if case .gitHub = failure { return "GitHub could not finish the sign-in. Try again in a moment." }
        return failure.localizedDescription
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(login == nil ? "Welcome to TTYrant" : "You’re connected")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.white)
            Text(
                login == nil
                    ? "Connect GitHub to see pull requests and issues next to the agents working on them."
                    : "Pull requests and issues will show next to the agents working on them."
            )
            .font(.system(size: 15))
            .foregroundStyle(Self.quiet)
            .padding(.top, 10)

            HStack(alignment: .top, spacing: 34) {
                stop("TTYrant") {
                    Image(nsImage: NSApp?.applicationIconImage ?? NSImage()).resizable().frame(width: 128, height: 128)
                }
                link.frame(width: 120, height: 128)
                stop(login ?? "GitHub") {
                    IconView(.gitHub, size: 64)
                        .foregroundStyle(.white)
                        .frame(width: 104, height: 104)
                        .background(Color(hex: 0x2b2e36), in: .rect(cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.12))
                        }
                        .frame(width: 128, height: 128)
                }
            }
            .padding(.top, 34)

            Spacer(minLength: 0)
            actions
        }
        .padding(.top, 48)
        .padding(.bottom, 26)
        .padding(.horizontal, 48)
        .frame(width: Self.size.width, height: Self.size.height)
        .background { background }
        .environment(\.colorScheme, .dark)
        .animation(.easeOut(duration: 0.25), value: login)
        .task { await accounts.check() }
    }

    private func stop(_ name: String, @ViewBuilder picture: () -> some View) -> some View {
        VStack(spacing: 8) {
            picture()
            Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(.white).lineLimit(1)
        }
        .frame(width: 160)
    }

    @ViewBuilder private var link: some View {
        if login != nil {
            IconView(.checkmarkCircleFilled, size: 60)
                .foregroundStyle(Self.orange)
                .accessibilityLabel("Connected")
        } else {
            Arrow()
                .stroke(Self.orange, style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                .frame(width: 112, height: 32)
                .opacity(isWaiting ? 0.4 : 1)
                .accessibilityHidden(true)
        }
    }

    // Return is no shortcut for connecting: this can come up while the user
    // types in a terminal.
    private var actions: some View {
        VStack(spacing: 12) {
            if login != nil {
                Button("Get Started", action: close).buttonStyle(BigButton()).keyboardShortcut(.cancelAction)
                quiet("Your accounts are in Settings, under Accounts.")
            } else if isWaiting {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Approve TTYrant in your browser…").font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                }
                .frame(height: 44)
                Button("Cancel") { Task { await accounts.cancelSignIn() } }.keyboardShortcut(.cancelAction)
            } else {
                if hasTried, let failure = accounts.failure {
                    Text(Self.explanation(of: failure)).font(.callout).foregroundStyle(Color(hex: 0xff8f85))
                }
                Button("Connect GitHub") {
                    hasTried = true
                    Task { await accounts.signIn(reach, from: .welcome) }
                }
                .buttonStyle(BigButton())
                HStack(spacing: 2) {
                    quiet("Access:")
                    Picker("Access", selection: $reach) {
                        ForEach(GitHubApp.Reach.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .buttonStyle(.borderless)
                    .fixedSize()
                }
                quiet(
                    reach == .allRepositories
                        ? "GitHub has no read-only access to private repositories, so this also allows writing to them."
                        : "Private repositories stay out of reach.")
                Button("Not Now", action: close)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .keyboardShortcut(.cancelAction)
                    .help(
                        agents.gitHub == .ready
                            ? "TTYrant uses the GitHub CLI until you connect. You can do that later in Settings, under Accounts."
                            : "You can connect later in Settings, under Accounts.")
            }
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Self.quiet)
    }

    private var background: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color(hex: 0x2b2e36), location: 0), .init(color: Color(hex: 0x17191d), location: 0.6),
                    .init(color: Color(hex: 0x101114), location: 1),
                ], startPoint: .top, endPoint: .bottom)
            RadialGradient(
                colors: [Color(hex: 0xff9f0a, opacity: 0.16), Color(hex: 0xff9f0a, opacity: 0)],
                center: UnitPoint(x: 0.5, y: 0.42), startRadius: 0, endRadius: 290)
        }
    }
}

private struct Arrow: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX - 4, y: rect.midY))
            path.move(to: CGPoint(x: rect.maxX - 20, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX - 20, y: rect.maxY))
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
    fileprivate init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}
