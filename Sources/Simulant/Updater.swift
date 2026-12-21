import AppKit
import Observation
import Sparkle

// Updates come from the appcast at SUFeedURL in Info.plist, published with each GitHub release by release.sh.
// Sparkle installs an update only when its EdDSA signature matches SUPublicEDKey, so a changed release file is refused.
// Simulant lives in the menu bar, so an update found by the daily check does not take focus. The panel shows it instead, and the person opens it from there.
@MainActor
@Observable
final class Updater: NSObject, SPUStandardUserDriverDelegate {
    // The version a scheduled check found, until the person looks at it or the update session ends.
    private(set) var available: String?
    private(set) var canCheck = false
    private(set) var checksAutomatically = false

    // nil when Info.plist has no feed, as in a build made without build-app.sh, so nothing tries to update it.
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    override init() {
        super.init()
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
        self.controller = controller
        checksAutomatically = controller.updater.automaticallyChecksForUpdates
        canCheck = controller.updater.canCheckForUpdates
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            let can = change.newValue ?? false
            Task { @MainActor in self?.canCheck = can }
        }
    }

    var isEnabled: Bool { controller != nil }

    func check() {
        NotificationCenter.default.post(name: .simulantPanelShouldClose, object: nil)
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    func setChecksAutomatically(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        checksAutomatically = controller?.updater.automaticallyChecksForUpdates ?? false
    }

    // Gentle reminders: Sparkle leaves a scheduled update to the app unless it would get focus anyway.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString
        MainActor.assumeIsolated {
            if !handleShowingUpdate, !state.userInitiated {
                available = version
            }
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { available = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { available = nil }
    }
}
