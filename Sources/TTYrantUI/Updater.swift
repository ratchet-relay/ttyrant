import AppKit
import Observation
import Sparkle

/// Checks for, downloads and installs new releases, with Sparkle. Only a
/// built app with the release key in its Info.plist can update itself: a
/// development build run from the command line has neither, and there this
/// stays off.
///
/// Sparkle checks on a timer while the app runs (`SUScheduledCheckInterval`,
/// a day, timed from the last check), not only at launch. A scheduled check
/// that finds a version while the app is in use posts a notification instead
/// of putting a window in front; one at launch shows Sparkle's window.
@MainActor @Observable
final class Updater: NSObject {
    static let shared = Updater()

    /// Each release attaches one appcast per chip, as it does one disk image per chip.
    static var feedURL: String {
        #if arch(arm64)
            "https://github.com/willfitch/ttyrant/releases/latest/download/appcast-silicon.xml"
        #else
            "https://github.com/willfitch/ttyrant/releases/latest/download/appcast-intel.xml"
        #endif
    }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// Whether this build updates itself.
    private(set) var isRunning = false
    /// False while a check or an update is under way.
    private(set) var canCheck = false
    private(set) var lastCheck: Date?
    private(set) var checksAutomatically = false
    private(set) var installsAutomatically = false
    /// A version a scheduled check found that the user has not looked at yet.
    private(set) var waiting: String?

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development build"
    }

    func start() {
        guard controller == nil, Bundle.main.bundleURL.pathExtension == "app",
            Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
        else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        do {
            try controller.updater.start()
        } catch {
            NSLog("The updater did not start: \(error)")
            return
        }
        self.controller = controller
        isRunning = true
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            // Sparkle changes it on the main thread.
            MainActor.assumeIsolated { self?.canCheck = updater.canCheckForUpdates }
        }
        refresh()
    }

    /// Checks now and shows what it finds, or brings forward an update
    /// already found.
    func checkNow() {
        guard let controller else {
            let alert = NSAlert.ttyrant()
            alert.messageText = "This copy of TTYrant does not update itself"
            alert.informativeText = "Only a released copy does. Build this one again to bring it up to date."
            alert.runModal()
            return
        }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    func setChecksAutomatically(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        refresh()
    }

    func setInstallsAutomatically(_ on: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = on
        refresh()
    }

    private func refresh() {
        guard let updater = controller?.updater else { return }
        lastCheck = updater.lastUpdateCheckDate
        checksAutomatically = updater.automaticallyChecksForUpdates
        installsAutomatically = updater.automaticallyDownloadsUpdates
    }

    private func stopWaiting() {
        waiting = nil
        AgentNotifier.shared.clearUpdate()
    }
}

extension Updater: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? { Self.feedURL }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        refresh()
    }
}

// Sparkle's user driver calls its delegate on the main thread, but its header does not say so.
extension Updater: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle's window comes up by itself only when the check came at launch.
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !state.userInitiated else { return }
        waiting = update.displayVersionString
        if !handleShowingUpdate {
            AgentNotifier.shared.postUpdate(version: update.displayVersionString) { [weak self] in self?.checkNow() }
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        stopWaiting()
    }

    func standardUserDriverWillFinishUpdateSession() {
        stopWaiting()
    }
}
