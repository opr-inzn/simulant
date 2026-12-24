import AppKit
import Observation
import Sparkle

// Updates come from the appcast at SUFeedURL in Info.plist, published with each GitHub release by release.sh.
// Sparkle installs an update only when its EdDSA signature matches SUPublicEDKey, so a changed release file is refused.
// Every 6 hours (SUScheduledCheckInterval) Sparkle checks and downloads a new version in the background. SImulant rarely quits,
// so instead of waiting for the quit that would install it, the panel shows Update, which installs it and opens SImulant again.
@MainActor
@Observable
final class Updater: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    // The version that is downloaded and installs on Update or on quit.
    private(set) var ready: String?
    // The version a scheduled check found but did not download, until the person looks at it or the update session ends.
    private(set) var available: String?
    private(set) var canCheck = false
    private(set) var checksAutomatically = false

    // nil when Info.plist has no feed, as in a build made without build-app.sh, so nothing tries to update it.
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var installNow: (() -> Void)?

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    override init() {
        super.init()
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        checksAutomatically = controller.updater.automaticallyChecksForUpdates
        // Checking and downloading are one setting.
        controller.updater.automaticallyDownloadsUpdates = checksAutomatically
        canCheck = controller.updater.canCheckForUpdates
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            let can = change.newValue ?? false
            Task { @MainActor in self?.canCheck = can }
        }
    }

    var isEnabled: Bool { controller != nil }

    // Installs a downloaded update right away, or else asks Sparkle to check, which shows its window.
    func update() {
        if let installNow {
            self.installNow = nil
            installNow()
            return
        }
        NotificationCenter.default.post(name: .simulantPanelShouldClose, object: nil)
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    func setChecksAutomatically(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        controller?.updater.automaticallyDownloadsUpdates = on
        checksAutomatically = controller?.updater.automaticallyChecksForUpdates ?? false
    }

    // A downloaded update would install when SImulant quits. Taking the block lets Update install it now.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        nonisolated(unsafe) let install = immediateInstallHandler
        MainActor.assumeIsolated {
            ready = version
            installNow = install
        }
        return true
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { Keeper.isRelaunching = true }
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
