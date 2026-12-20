import Foundation
import Observation
import TTYrantKit

/// The keybindings, kept in step with their file in both directions.
@MainActor
@Observable
final class KeybindingStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/keybindings.json")

    private(set) var keybindings = Keybindings()
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var file: WatchedFile?

    func start() {
        let file = WatchedFile(url: Self.fileURL) { [weak self] data in
            self?.set(Keybindings(userJSON: data))
        }
        self.file = file
        file.start()
    }

    func ensureFileExists() {
        file?.ensureExists(initial: Data("{\n}\n".utf8))
    }

    /// Changes the bindings and saves them.
    func edit(_ change: (inout Keybindings) -> Void) {
        var updated = keybindings
        change(&updated)
        guard updated != keybindings else { return }
        file?.write(updated.encoded())
        set(updated)
    }

    private func set(_ updated: Keybindings) {
        guard updated != keybindings else { return }
        keybindings = updated
        onChange?()
    }
}

/// The terminals' look, kept in step with the config file in both directions.
@MainActor
@Observable
final class AppearanceStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/config.json")

    private(set) var appearance = Appearance()
    /// The colors of the user's own that the last theme pick dropped, kept
    /// until the app quits so the pick can be taken back.
    private(set) var colorsSetAside: Appearance.OwnColors?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var file: WatchedFile?

    func start() {
        let file = WatchedFile(url: Self.fileURL) { [weak self] data in
            self?.set(Appearance(json: data))
        }
        self.file = file
        file.start()
    }

    func ensureFileExists() {
        file?.ensureExists(initial: appearance.encoded())
    }

    func edit(_ change: (inout Appearance) -> Void) {
        var updated = appearance
        change(&updated)
        guard updated != appearance else { return }
        file?.write(updated.encoded())
        set(updated)
    }

    /// Switches to a theme. It shows whole, so colors the file had of its own
    /// go; they are set aside for `putOwnColorsBack`.
    func use(_ theme: Theme) {
        if appearance.overridesThemeColors { colorsSetAside = appearance.ownColors }
        edit { $0.use(theme) }
    }

    /// Puts back the colors the last theme pick dropped, over the theme in use now.
    func putOwnColorsBack() {
        guard let colors = colorsSetAside else { return }
        colorsSetAside = nil
        edit { $0.ownColors = colors }
    }

    private func set(_ updated: Appearance) {
        guard updated != appearance else { return }
        appearance = updated
        onChange?()
    }
}
