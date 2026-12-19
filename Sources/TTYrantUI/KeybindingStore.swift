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

    private func set(_ updated: Appearance) {
        guard updated != appearance else { return }
        appearance = updated
        onChange?()
    }
}
