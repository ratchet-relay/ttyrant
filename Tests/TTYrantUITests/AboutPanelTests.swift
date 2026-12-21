import AppKit
import Foundation
import Testing
@testable import TTYrantUI

@MainActor struct AboutPanelTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The bundled copy of each license, and the file it is copied from. Sparkle's comes
    /// from its package, which leaves no copy in the repository.
    private static let sources: [String: String] = [
        "License-TTYrant": "LICENSE",
        "License-SwiftTerm": "Vendor/SwiftTerm/LICENSE",
        "License-PostgreSQL": "Vendor/libpq/LICENSE-PostgreSQL.txt",
        "License-OpenSSL": "Vendor/libpq/LICENSE-OpenSSL.txt",
    ]

    @Test func everyNoticeShipsItsLicenseText() throws {
        for notice in [AboutPanel.ownLicense] + AboutPanel.thirdParty {
            let url = try #require(AboutPanel.url(of: notice), "\(notice.resource).txt is not in the bundle")
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.count > 500, "\(notice.resource) looks empty")
        }
    }

    @Test func bundledCopiesMatchTheirSources() throws {
        for (resource, path) in Self.sources {
            let notice = try #require((AboutPanel.thirdParty + [AboutPanel.ownLicense]).first { $0.resource == resource })
            let bundled = try String(contentsOf: #require(AboutPanel.url(of: notice)), encoding: .utf8)
            let source = try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
            #expect(bundled == source, "\(resource) differs from \(path): copy it again")
        }
    }

    @Test func sparklesTextNamesSparkle() throws {
        let notice = try #require(AboutPanel.thirdParty.first { $0.resource == "License-Sparkle" })
        let text = try String(contentsOf: #require(AboutPanel.url(of: notice)), encoding: .utf8)
        #expect(text.contains("Andy Matuschak"))
    }

    @Test func theMarkdownPackagesTextsNameThemAndKeepTheNotice() throws {
        let markdown = try #require(AboutPanel.thirdParty.first { $0.resource == "License-SwiftMarkdown" })
        let text = try String(contentsOf: #require(AboutPanel.url(of: markdown)), encoding: .utf8)
        #expect(text.contains("Apache License"))
        #expect(text.contains("The Swift Markdown Project"))
        let cmark = try #require(AboutPanel.thirdParty.first { $0.resource == "License-cmark" })
        #expect(try String(contentsOf: #require(AboutPanel.url(of: cmark)), encoding: .utf8).contains("John MacFarlane"))
    }

    @Test func creditsLinkEveryLicense() {
        let credits = AboutPanel.credits()
        var links: [URL] = []
        credits.enumerateAttribute(.link, in: NSRange(location: 0, length: credits.length)) { value, _, _ in
            if let url = value as? URL { links.append(url) }
        }
        #expect(links.map(\.lastPathComponent).sorted() == ([AboutPanel.ownLicense] + AboutPanel.thirdParty).map { "\($0.resource).txt" }.sorted())
    }
}
