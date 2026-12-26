import AppKit
import SwiftUI

/// The About dialog, on a window: version, copyright and the license. The
/// third-party software the app includes is not listed: one link shows the
/// license texts, which ship in the app because those licenses require them
/// to travel with the binary.
enum AboutPanel {
    struct Notice: Identifiable {
        var id: String { resource }
        let name: String
        let license: String
        /// The text's file name in the resource bundle, without `.txt`.
        let resource: String
        /// Its copyright line, shown in the window with the app's own, for a
        /// license that asks for that (the LGPL does).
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

    @MainActor private static var shown: DialogSheet?

    /// Shows it on a window, as the dialogs that make something are shown.
    /// Its Close button, and so Escape, takes it away.
    @MainActor @discardableResult static func show(on window: NSWindow?) -> DialogSheet? {
        if let shown { return shown }
        shown = DialogSheet.show(AboutView(close: { close() }), titled: "About TTYrant", on: window)
        return shown
    }

    @MainActor static func close() {
        shown?.close()
        shown = nil
    }

    @MainActor static func open(_ notice: Notice) {
        if let url = url(of: notice) { NSWorkspace.shared.open(url) }
    }

    /// The text of every license the app carries, its own first.
    static var licenses: [URL] { ([ownLicense] + thirdParty).compactMap(url(of:)) }

    /// Shows the license texts in the Finder, where each opens.
    @MainActor static func showLicenses() {
        NSWorkspace.shared.activateFileViewerSelecting(licenses)
    }
}

struct AboutView: View {
    var close: () -> Void = {}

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

            Spacer(minLength: 16)
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Text("Includes open source software, each under its own license.")
                    LinkButton(title: "Licenses", help: "Show the license texts") { AboutPanel.showLicenses() }
                }
                // The LGPL asks for the library's copyright notice beside the app's own.
                if let library = AboutPanel.thirdParty.first(where: { $0.copyright != nil }), let copyright = library.copyright {
                    HStack(spacing: 4) {
                        Text("\(library.name), under the")
                        LicenseLink(title: library.license, notice: library)
                    }
                    .padding(.top, 6)
                    Text(copyright)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(AboutPanel.copyright)
                    .padding(.top, 10)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 40)
            Button("Close", action: close)
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .keyboardShortcut(.cancelAction)
                .padding(.top, 22)
                .padding(.bottom, 26)
        }
        .frame(width: 520, height: 470)
        .background { DialogBackground() }
    }
}

/// A license's name, which opens its text.
private struct LicenseLink: View {
    let title: String
    let notice: AboutPanel.Notice

    var body: some View {
        LinkButton(title: title, help: "Read the license") { AboutPanel.open(notice) }
            .disabled(AboutPanel.url(of: notice) == nil)
    }
}

/// Text in the accent color that does something, underlined under the pointer.
private struct LinkButton: View {
    let title: String
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .underline(isHovered)
            .onHover { isHovered = $0 }
            .help(help)
    }
}
