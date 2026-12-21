import AppKit

/// The About panel: version, copyright, the license, and the third-party
/// software the app includes, each linked to its license text in the bundle.
/// The texts ship in the app because the licenses of what it includes require
/// them to travel with the binary.
enum AboutPanel {
    struct Notice {
        let name: String
        let license: String
        /// The text's file name in the resource bundle, without `.txt`.
        let resource: String
    }

    static let ownLicense = Notice(name: "TTYrant", license: "GPL-3.0", resource: "License-TTYrant")

    /// Keep in step with THIRD_PARTY_NOTICES.md.
    static let thirdParty: [Notice] = [
        Notice(name: "SwiftTerm", license: "MIT", resource: "License-SwiftTerm"),
        Notice(name: "Sparkle", license: "MIT", resource: "License-Sparkle"),
        Notice(name: "PostgreSQL (libpq)", license: "PostgreSQL License", resource: "License-PostgreSQL"),
        Notice(name: "OpenSSL", license: "Apache License 2.0", resource: "License-OpenSSL"),
        Notice(name: "Swift Markdown", license: "Apache License 2.0", resource: "License-SwiftMarkdown"),
        Notice(name: "cmark-gfm", license: "BSD 2-Clause and MIT", resource: "License-cmark"),
    ]

    static func url(of notice: Notice) -> URL? {
        Bundle.module.url(forResource: notice.resource, withExtension: "txt")
    }

    @MainActor static func show() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits(),
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "Copyright © 2026 Will Fitch",
        ])
    }

    /// Clicking a link opens the text in the app that handles plain text.
    static func credits() -> NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.paragraphSpacing = 2
        let plain: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: center,
        ]
        let heading = plain.merging([.font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize)]) { $1 }
        let text = NSMutableAttributedString()

        func line(_ notice: Notice) {
            text.append(NSAttributedString(string: "\(notice.name): ", attributes: plain))
            var link = plain
            if let url = url(of: notice) { link[.link] = url }
            text.append(NSAttributedString(string: notice.license, attributes: link))
            text.append(NSAttributedString(string: "\n", attributes: plain))
        }

        text.append(NSAttributedString(string: "Free software under the ", attributes: plain))
        var own = plain
        if let url = url(of: ownLicense) { own[.link] = url }
        text.append(NSAttributedString(string: "GNU GPL, version 3", attributes: own))
        text.append(NSAttributedString(string: ".\nThe TTYrant name and icon are not licensed for reuse.\n\n", attributes: plain))
        text.append(NSAttributedString(string: "Includes\n", attributes: heading))
        thirdParty.forEach(line)
        return text
    }
}
