import AppKit
import SwiftUI

/// The About window: version, copyright, the license, and the third-party
/// software the app includes, each linked to its license text in the bundle.
/// The texts ship in the app because the licenses of what it includes require
/// them to travel with the binary.
enum AboutPanel {
    struct Notice: Identifiable {
        var id: String { resource }
        let name: String
        let license: String
        /// The text's file name in the resource bundle, without `.txt`.
        let resource: String
        /// Its copyright line, shown with the app's own, for a license that
        /// asks for that (the LGPL does).
        var copyright: String? = nil
    }

    static let ownLicense = Notice(name: "TTYrant", license: "GPL-3.0", resource: "License-TTYrant")

    /// Keep in step with THIRD_PARTY_NOTICES.md.
    static let thirdParty: [Notice] = [
        Notice(name: "SwiftTerm", license: "MIT", resource: "License-SwiftTerm"),
        Notice(name: "Sparkle", license: "MIT", resource: "License-Sparkle"),
        Notice(name: "PostgreSQL (libpq)", license: "PostgreSQL License", resource: "License-PostgreSQL"),
        Notice(
            name: "MariaDB Connector/C", license: "LGPL-2.1-or-later", resource: "License-MariaDB-Connector-C",
            copyright: "Copyright © MySQL AB, Monty Program AB, MariaDB Corporation and others; every notice is in its license text"),
        Notice(name: "OpenSSL", license: "Apache License 2.0", resource: "License-OpenSSL"),
        Notice(name: "Swift Markdown", license: "Apache License 2.0", resource: "License-SwiftMarkdown"),
        Notice(name: "cmark-gfm", license: "BSD 2-Clause and MIT", resource: "License-cmark"),
        Notice(name: "Iconaut", license: "MIT", resource: "License-Iconaut"),
        // With those of what it ports to Swift: vscode-textmate, Shiki and vscode-oniguruma.
        Notice(name: "shiki-swift", license: "MIT", resource: "License-ShikiSwift"),
        Notice(name: "Oniguruma", license: "BSD 2-Clause", resource: "License-Oniguruma"),
    ]

    static let copyright = "Copyright © 2026 Will Fitch"

    static func url(of notice: Notice) -> URL? {
        Bundle.module.url(forResource: notice.resource, withExtension: "txt")
    }

    /// The version as the bundle has it, with its build when that says more.
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let short = info["CFBundleShortVersionString"] as? String else { return "Development build" }
        if let build = info["CFBundleVersion"] as? String, build != short { return "Version \(short) (\(build))" }
        return "Version \(short)"
    }

    @MainActor private static var window: NSWindow?

    /// Shows the window, or brings forward the one already open.
    @MainActor static func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = AboutWindow(contentViewController: NSHostingController(rootView: AboutView()))
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.title = "About TTYrant"
        window.setContentSize(NSSize(width: 520, height: 700))
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens a license text in the app that handles plain text.
    @MainActor static func open(_ notice: Notice) {
        if let url = url(of: notice) { NSWorkspace.shared.open(url) }
    }
}

/// Closes on Escape as well as Command-W.
private final class AboutWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { close() }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp?.applicationIconImage ?? NSImage())
                    .resizable()
                    .frame(width: 112, height: 112)
                    .padding(.bottom, 6)
                Text("TTYrant")
                    .font(.system(size: 26, weight: .bold))
                Text(AboutPanel.version)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.top, 36)

            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Text("Free software under the")
                    LicenseLink(title: "GNU GPL, version 3", notice: AboutPanel.ownLicense)
                }
                Text("The TTYrant name and icon are not licensed for reuse.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.top, 18)

            VStack(alignment: .leading, spacing: 8) {
                Text("INCLUDES")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                VStack(spacing: 0) {
                    ForEach(Array(AboutPanel.thirdParty.enumerated()), id: \.element.id) { index, notice in
                        if index > 0 { Divider().padding(.leading, 12) }
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(notice.name)
                                if let copyright = notice.copyright {
                                    Text(copyright)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 12)
                            LicenseLink(title: notice.license, notice: notice)
                        }
                        .font(.callout)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
            }
            .padding(.horizontal, 40)
            .padding(.top, 28)

            Spacer(minLength: 16)
            Text(AboutPanel.copyright)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 20)
        }
        .frame(width: 520, height: 700)
    }
}

/// A license's name, which opens its text.
private struct LicenseLink: View {
    let title: String
    let notice: AboutPanel.Notice
    @State private var isHovered = false

    var body: some View {
        Button(title) { AboutPanel.open(notice) }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .underline(isHovered)
            .onHover { isHovered = $0 }
            .help("Read the license")
            .disabled(AboutPanel.url(of: notice) == nil)
    }
}
