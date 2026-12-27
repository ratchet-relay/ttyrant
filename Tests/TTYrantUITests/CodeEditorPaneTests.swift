import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The Code Editor page of Settings, in a window that is never shown. SwiftUI draws the picker and the buttons
/// itself, with nothing of AppKit's to press and no menu to read: a pick is made on the page's own binding, and
/// "Restore Defaults" by the change its button makes. A width is typed into its field.
@MainActor
@Suite struct CodeEditorPaneTests {
    @MainActor private final class Page {
        let store: AppearanceStore
        let pane: CodeEditorPane
        let host: NSHostingView<CodeEditorPane>
        let window: NSWindow
        private let folder: URL
        private let languages: EditorLanguages

        init(languages: EditorLanguages = .standard) throws {
            _ = NSApplication.shared
            self.languages = languages
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            store = AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { true })
            store.start()
            pane = CodeEditorPane(store: store, openFile: { _ in }, languages: languages)
            host = NSHostingView(rootView: pane)
            host.frame = NSRect(x: 0, y: 0, width: SettingsView.detailWidth, height: 900)
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        func close() {
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }

        private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

        /// The fields of the widths, from the top of the page down.
        var fields: [NSTextField] {
            host.layoutSubtreeIfNeeded()
            return views(in: host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        }

        /// Each language's pick, as the page hands it to its picker: how SwiftUI draws a picker differs from
        /// one macOS to the next, so what is drawn is not read. The widths are those drawn.
        var picks: [String] { languages.listed.map { pane.usesSpaces(of: $0.id).wrappedValue ? "Spaces" : "Tabs" } }
        var widths: [String] { fields.map { $0.stringValue } }

        /// Types a width and takes it. No key is pressed: the text goes to the field's editor.
        func type(_ text: String, inField index: Int) throws {
            let field = try #require(fields.indices.contains(index) ? fields[index] : nil)
            #expect(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            // What Return does.
            #expect(NSApp.sendAction(try #require(field.action), to: field.target, from: field))
            #expect(window.makeFirstResponder(nil))
        }

        func indent(_ id: String) -> CodeIndent { store.appearance.editorIndent(of: id) }
    }

    @Test func sqlAndBashAreListedAndKeepTheirValuesApart() async throws {
        let page = try Page()
        defer { page.close() }
        #expect(await waitUntil { page.widths == ["4", "4"] })
        #expect(page.picks == ["Tabs", "Tabs"])
        #expect(page.store.appearance.editorIndents.isEmpty)

        page.pane.usesSpaces(of: "sql").wrappedValue = true
        #expect(page.indent("sql") == CodeIndent(usesSpaces: true, width: 4) && page.indent("bash") == .standard)
        #expect(await waitUntil { page.picks == ["Spaces", "Tabs"] })

        try page.type("8", inField: 1)
        #expect(await waitUntil { page.indent("bash") == CodeIndent(usesSpaces: false, width: 8) })
        #expect(page.indent("sql") == CodeIndent(usesSpaces: true, width: 4))
        #expect(await waitUntil { page.widths == ["4", "8"] })

        try page.type("2", inField: 0)
        #expect(await waitUntil { page.indent("sql") == CodeIndent(usesSpaces: true, width: 2) })
        #expect(page.indent("bash") == CodeIndent(usesSpaces: false, width: 8))
        #expect(page.picks == ["Spaces", "Tabs"])
    }

    @Test func aWidthIsHeldToOneToSixteen() async throws {
        let page = try Page()
        defer { page.close() }
        #expect(await waitUntil { page.widths == ["4", "4"] })
        try page.type("40", inField: 0)
        #expect(await waitUntil { page.indent("sql").width == 16 && page.widths == ["16", "4"] })
        try page.type("0", inField: 0)
        #expect(await waitUntil { page.indent("sql").width == 1 && page.widths == ["1", "4"] })
        // Not a number: what is set stays.
        try page.type("wide", inField: 0)
        #expect(await waitUntil { page.widths == ["1", "4"] })
        #expect(page.indent("sql").width == 1 && page.indent("bash") == .standard)
    }

    @Test func restoreDefaultsPutsEveryLanguageBack() async throws {
        let page = try Page()
        defer { page.close() }
        #expect(await waitUntil { page.widths == ["4", "4"] })
        page.pane.usesSpaces(of: "sql").wrappedValue = true
        page.pane.usesSpaces(of: "bash").wrappedValue = true
        try page.type("2", inField: 1)
        #expect(await waitUntil { page.indent("bash").width == 2 })
        #expect(await waitUntil { page.picks == ["Spaces", "Spaces"] && page.widths == ["4", "2"] })
        // Something of another page stays.
        page.store.edit { $0.databaseCompletes.toggle() }
        let completes = page.store.appearance.databaseCompletes

        page.store.edit { $0 = $0.withDefaultCodeEditor }
        #expect(page.store.appearance.editorIndents.isEmpty && page.store.appearance.databaseCompletes == completes)
        #expect(await waitUntil { page.picks == ["Tabs", "Tabs"] && page.widths == ["4", "4"] })
    }

    @Test func aRegistryWithAnotherLanguageListsItToo() async throws {
        let languages = EditorLanguages()
        languages.register(.sql, name: "SQL") { .sql($0) }
        languages.register(.bash, name: "Bash") { .bash($0) }
        languages.register(.words, name: "Words") { .words($0) }
        let page = try Page(languages: languages)
        defer { page.close() }
        #expect(await waitUntil { page.widths == ["4", "4", "4"] })
        #expect(page.picks == ["Tabs", "Tabs", "Tabs"])

        try page.type("3", inField: 2)
        #expect(await waitUntil { page.indent("words").width == 3 })
        page.pane.usesSpaces(of: "words").wrappedValue = true
        #expect(await waitUntil { page.picks == ["Tabs", "Tabs", "Spaces"] && page.widths == ["4", "4", "3"] })
        #expect(page.store.appearance.editorIndents == ["words": CodeIndent(usesSpaces: true, width: 3)])
    }
}
