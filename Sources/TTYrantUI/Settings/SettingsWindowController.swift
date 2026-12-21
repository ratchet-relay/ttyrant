import AppKit
import SwiftUI
import TTYrantKit

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case appearance
    case terminal
    case workspaces
    case git
    case agents
    case databases
    case keybindings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .terminal: "Terminal"
        case .workspaces: "Workspaces"
        case .git: "Git"
        case .agents: "Agents"
        case .databases: "Databases"
        case .keybindings: "Keyboard Shortcuts"
        }
    }

    var summary: String {
        switch self {
        case .general:
            "Updates, and settings for the app as a whole."
        case .appearance:
            "Choose the theme, which colors the whole window, and the font of the app's own text: tab titles, panels and the status bar."
        case .terminal:
            "Set the font, colors, background, cursor and selection of every terminal. Changes apply to open terminals as you make them."
        case .workspaces:
            "Choose what the Workspaces panel shows under each workspace."
        case .git:
            "Choose what the Git panel lists and asks, and how it shows a diff."
        case .agents:
            "Choose what the Agents panel shows of each agent, and when to mark one due a /clear."
        case .databases:
            "Choose how query tabs use their connections and what the Connections panel lists."
        case .keybindings:
            "Choose the keys that run each action; an action can have several. Custom shortcuts type text into the terminal or run a command. Changes apply as you make them."
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .appearance: "paintpalette.fill"
        case .terminal: "apple.terminal.fill"
        case .workspaces: "square.stack.3d.up.fill"
        case .git: "arrow.triangle.branch"
        case .agents: "sparkles"
        case .databases: "cylinder.split.1x2.fill"
        case .keybindings: "keyboard.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: .gray
        case .appearance: .purple
        case .terminal: .blue
        case .workspaces: .indigo
        case .git: .orange
        case .agents: .teal
        case .databases: .green
        case .keybindings: .gray
        }
    }

    /// The section `offset` places down the sidebar, stopping at either end.
    func stepped(by offset: Int) -> SettingsSection {
        let all = Self.allCases
        let index = all.firstIndex(of: self)! + offset
        return all[min(max(index, 0), all.count - 1)]
    }
}

/// The rounded colored tile System Settings puts beside each section.
struct SettingsIcon: View {
    let section: SettingsSection
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(section.color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: section.symbol)
                    .font(.system(size: size * 0.5, weight: .medium))
                    .foregroundStyle(.white)
            }
    }
}

/// Where the name in a page's header card is, from the top of the window.
/// Far above the window when there is no header on screen.
private struct HeaderTitleKey: PreferenceKey {
    static let defaultValue = -CGFloat.infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The card at the top of a section: its icon, name and what it is for.
private struct SettingsHeader: View {
    let section: SettingsSection

    var body: some View {
        Section {
            VStack(spacing: 6) {
                SettingsIcon(section: section, size: 52)
                Text(section.title)
                    .font(.title2.bold())
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: HeaderTitleKey.self, value: geometry.frame(in: .global).minY)
                        }
                    }
                Text(section.summary)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }
}

/// One section's page, laid out the way System Settings does it: the rows
/// scroll under the title bar, which has no background at all, and the
/// section's name appears there as the name in the header card scrolls away.
struct SettingsPage<Content: View>: View {
    let section: SettingsSection
    var showsHeader = true
    @ViewBuilder var content: Content

    @State private var headerTitleTop = HeaderTitleKey.defaultValue

    private var showsTitle: Bool { headerTitleTop < SettingsView.titleBarHeight - 12 }

    var body: some View {
        Form {
            if showsHeader { SettingsHeader(section: section) }
            content
        }
        .formStyle(.grouped)
        // The window's own background shows, so the page and the title bar are one color.
        .scrollContentBackground(.hidden)
        // The first card starts where the title bar ends.
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: SettingsView.titleBarHeight - SettingsView.formTopPadding)
        }
        // Rows fade out as they pass under the title bar, so the name stays readable.
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.1), .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: SettingsView.titleBarHeight)
                Color.black
            }
        }
        .onPreferenceChange(HeaderTitleKey.self) { [$headerTitleTop] top in
            $headerTitleTop.wrappedValue = top
        }
        .overlay(alignment: .topLeading) {
            Text(section.title)
                .font(.system(size: 15, weight: .semibold))
                .padding(.leading, 20)
                .frame(height: SettingsView.titleBarHeight)
                .opacity(showsTitle ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: showsTitle)
                .allowsHitTesting(false)
        }
    }
}

/// The floating panel on the left: a search field and the sections.
private struct SettingsSidebar: View {
    @Binding var section: SettingsSection
    @Binding var query: String

    @FocusState private var listHasFocus: Bool

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $query).textFieldStyle(.plain)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.bottom, 10)

            VStack(spacing: 2) {
                ForEach(SettingsSection.allCases) { item in
                    let selected = item == section
                    Button {
                        section = item
                        listHasFocus = true
                    } label: {
                        HStack(spacing: 8) {
                            SettingsIcon(section: item, size: 20)
                            Text(item.title)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 32)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            // The list takes the keys, not each row, so the arrows step
            // through the sections the way System Settings does.
            .focusable()
            .focused($listHasFocus)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { step(-1) }
            .onKeyPress(.downArrow) { step(1) }
            .onAppear { listHasFocus = true }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        // The traffic lights have the top of the panel.
        .padding(.top, SettingsView.titleBarHeight)
        .padding(.bottom, 10)
        .frame(width: SettingsView.sidebarWidth - SettingsView.panelInset)
        .modifier(PanelBackground())
        .padding([.leading, .vertical], SettingsView.panelInset)
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        section = section.stepped(by: offset)
        return .handled
    }
}

private struct PanelBackground: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

struct SettingsView: View {
    /// The traffic lights are centered in this much of the window's top.
    static var titleBarHeight: CGFloat { 52 }
    /// What a grouped form leaves above its first section.
    static var formTopPadding: CGFloat { 20 }
    static var panelInset: CGFloat { 8 }
    static var sidebarWidth: CGFloat { 220 }
    static var detailWidth: CGFloat { 495 }

    let keybindings: KeybindingStore
    let appearance: AppearanceStore
    let agents: AgentStore
    let openFile: (URL) -> Void

    @State private var section = SettingsSection.general
    @State private var query = ""

    var body: some View {
        // Fixed columns in a plain stack: a split view would add a divider
        // to drag and its own ideas about the title bar.
        HStack(spacing: 0) {
            SettingsSidebar(section: $section, query: $query)
            Group {
                switch section {
                case .general: GeneralPane()
                case .appearance: AppearancePane(store: appearance, openFile: openFile)
                case .terminal: TerminalSettingsPane(store: appearance, openFile: openFile)
                case .workspaces: WorkspacesPane(store: appearance, openFile: openFile)
                case .git: GitPane(store: appearance, openFile: openFile)
                case .agents: AgentsPane(store: appearance, agents: agents, openFile: openFile)
                case .databases: DatabasesPane(store: appearance, openFile: openFile)
                case .keybindings: KeybindingsPane(store: keybindings, query: query, openFile: openFile)
                }
            }
            .frame(width: Self.detailWidth)
        }
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: query) {
            if !query.isEmpty { section = .keybindings }
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    init(keybindings: KeybindingStore, appearance: AppearanceStore, agents: AgentStore, openFile: @escaping (URL) -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 715, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        let host = NSHostingController(
            rootView: SettingsView(keybindings: keybindings, appearance: appearance, agents: agents, openFile: openFile))
        window.contentViewController = host
        window.title = "Settings"
        window.titleVisibility = .hidden
        // An empty toolbar gives the tall title bar of System Settings, and
        // a transparent one lets the page scroll under it.
        window.toolbar = NSToolbar(identifier: "settings")
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // One width, like System Settings; only the height changes.
        let width = SettingsView.sidebarWidth + SettingsView.detailWidth
        window.contentMinSize = NSSize(width: width, height: 420)
        window.contentMaxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        window.setContentSize(NSSize(width: width, height: 620))
        window.center()
        window.setFrameAutosaveName("Settings")
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.titleVisibility = .hidden
    }

    /// Ends editing in whatever field has focus, so a value typed and not
    /// yet entered is taken rather than lost with the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.makeFirstResponder(nil)
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        ChordRecorder.shared.cancel()
    }
}
