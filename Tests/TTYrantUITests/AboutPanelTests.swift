import AppKit
import Foundation
import SwiftUI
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
        "License-OpenSSL": "Vendor/openssl/LICENSE-OpenSSL.txt",
        "License-MariaDB-Connector-C": "Vendor/mariadb/LICENSE-MariaDB-Connector-C.txt",
        "License-FreeTDS": "Vendor/freetds/LICENSE-FreeTDS.txt",
        "License-Iconaut": "Vendor/iconaut/LICENSE",
        "License-Oniguruma": "Vendor/shiki-swift/Sources/COniguruma/LICENSE.txt",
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

    /// The LGPL asks for the library's copyright notice wherever the app shows its own.
    @Test func connectorCShowsItsCopyrightAndItsTextListsEveryHolder() throws {
        let notice = try #require(AboutPanel.thirdParty.first { $0.resource == "License-MariaDB-Connector-C" })
        #expect(notice.copyrightHolders.contains("MariaDB Corporation"))
        let text = try String(contentsOf: #require(AboutPanel.url(of: notice)), encoding: .utf8)
        for holder in ["MySQL AB", "Monty Program", "MariaDB Corporation", "GNU LESSER GENERAL PUBLIC LICENSE"] {
            #expect(text.contains(holder), "the license text does not name \(holder)")
        }
    }

    /// One block for all of them: a library left out of it would be left out without a word.
    @Test func everyLibraryUnderTheLGPLIsShownWithItsCopyright() {
        let libraries = AboutPanel.thirdParty.filter { $0.license.contains("LGPL") || !$0.copyrightHolders.isEmpty }
        #expect(libraries.map(\.name) == ["MariaDB Connector/C", "FreeTDS"])
        for library in libraries {
            #expect(library.license.hasPrefix("LGPL"), "the block says \(library.name) is under the LGPL")
            #expect(!library.copyrightHolders.isEmpty)
            #expect(AboutPanel.lgplNames.contains(library.name))
            for holder in library.copyrightHolders { #expect(AboutPanel.lgplCopyright.contains(holder)) }
        }
        #expect(AboutPanel.lgplNames == "MariaDB Connector/C and FreeTDS")
    }

    @Test func freeTDSsTextNamesItsHoldersAndHasItsLicenses() throws {
        let notice = try #require(AboutPanel.thirdParty.first { $0.resource == "License-FreeTDS" })
        let text = try String(contentsOf: #require(AboutPanel.url(of: notice)), encoding: .utf8)
        for part in notice.copyrightHolders + ["James K. Lowden", "GNU LIBRARY GENERAL PUBLIC LICENSE", "Bjoern Hoehrmann", "Permission is hereby granted"] {
            #expect(text.contains(part), "the license text does not have \(part)")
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

    /// On a window, as New Connection is, and one at a time.
    @Test func itIsASheetThatCloseTakesAway() throws {
        let parent = NSWindow(
            contentRect: NSRect(x: -4000, y: 0, width: 800, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let shown = try #require(AboutPanel.show(on: parent))
        let sheet = try #require(parent.attachedSheet)
        #expect(sheet.standardWindowButton(.closeButton) == nil)
        #expect(AboutPanel.show(on: parent) === shown)
        AboutPanel.close()
        #expect(parent.attachedSheet == nil)
        parent.close()
    }

    /// One text for the library and for what it ports to Swift, each with its notice.
    @Test func shikiSwiftsTextHasThoseOfWhatItPorts() throws {
        let notice = try #require(AboutPanel.thirdParty.first { $0.resource == "License-ShikiSwift" })
        let text = try String(contentsOf: #require(AboutPanel.url(of: notice)), encoding: .utf8)
        for path in ["LICENSE", "LICENSES/vscode-textmate.txt", "LICENSES/Shiki.txt", "LICENSES/vscode-oniguruma.txt"] {
            let source = try String(contentsOf: Self.root.appendingPathComponent("Vendor/shiki-swift/" + path), encoding: .utf8)
            #expect(text.contains(source.trimmingCharacters(in: .newlines)), "\(path) is not in License-ShikiSwift: put it together again")
        }
    }

    @Test func theLicensesLinkShowsEveryText() {
        #expect(AboutPanel.licenses.count == AboutPanel.thirdParty.count + 1)
    }

    /// Draws the window in the dark and in the light: set `ABOUT_SHOT` to a file, for the dark one.
    @Test func theWindowIsDrawn() throws {
        for (name, suffix) in [(NSAppearance.Name.darkAqua, ""), (.aqua, "-light")] {
            let view = NSHostingView(rootView: AboutView())
            view.appearance = NSAppearance(named: name)
            view.frame = NSRect(x: 0, y: 0, width: 520, height: 470)
            view.layoutSubtreeIfNeeded()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            if let path = ProcessInfo.processInfo.environment["ABOUT_SHOT"] {
                let url = URL(fileURLWithPath: path)
                let file = url.deletingPathExtension().lastPathComponent + suffix + "." + url.pathExtension
                try rep.representation(using: .png, properties: [:])?.write(to: url.deletingLastPathComponent().appendingPathComponent(file))
            }
        }
        #expect(AboutPanel.version == "Development build")
    }
}
