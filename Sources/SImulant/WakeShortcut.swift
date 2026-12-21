import AppKit
import CryptoKit

// A "Wake Mac" shortcut for the iPhone that opens the wake link in the background, so it can run from Siri, the Action Button, Control Centre or the Lock Screen instead of Safari.
// The Shortcuts app only imports signed shortcut files, and signing goes through Apple, so it takes a few seconds and needs a network connection.
enum WakeShortcut {
    static let name = "Wake Mac"

    // Signed once per topic and kept, so the menu is ready the next time the panel opens.
    // One signing at a time: a panel that closes and opens again mid-signing asks again, and a second run would delete the first one's files.
    // The queue also keeps the slow shortcuts command off Swift's shared threads.
    private static let queue = DispatchQueue(label: "local.simulant.shortcut")

    static func signedFile(for link: URL) async -> URL? {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: make(link)) }
        }
    }

    nonisolated private static func make(_ link: URL) -> URL? {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "local.simulant/Shortcut")
        // Named after a hash of the link, so a new topic gets a new shortcut and the topic itself stays out of folder names.
        let folder = caches.appending(path: SHA256.hash(data: Data(link.absoluteString.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
        let signed = folder.appending(path: "\(name).shortcut")
        if fm.fileExists(atPath: signed.path) { return signed }

        // A new topic replaces the old shortcut, whose link no longer wakes the Mac.
        try? fm.removeItem(at: caches)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let unsigned = folder.appending(path: "unsigned.shortcut")
        guard let data = try? PropertyListSerialization.data(fromPropertyList: workflow(link), format: .binary, options: 0),
              (try? data.write(to: unsigned)) != nil else { return nil }
        defer { try? fm.removeItem(at: unsigned) }
        // Apple's signing service sometimes fails a request after about 16 seconds and signs the same file when asked again, so it gets three tries.
        for attempt in 1...3 {
            let status = runStatus("/usr/bin/shortcuts", ["sign", "--mode", "anyone", "--input", unsigned.path, "--output", signed.path])
            if status == 0, fm.fileExists(atPath: signed.path) { return signed }
            try? fm.removeItem(at: signed)
            if attempt < 3 { Thread.sleep(forTimeInterval: 2) }
        }
        return nil
    }

    // Get Contents of URL on the wake link, which posts the message the sleeping Mac looks for, then a notification that it was sent.
    nonisolated private static func workflow(_ link: URL) -> [String: Any] {
        [
            "WFWorkflowClientVersion": "2605.0.5",
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowIcon": ["WFWorkflowIconStartColor": 463140863, "WFWorkflowIconGlyphNumber": 59511],
            "WFWorkflowImportQuestions": [Any](),
            "WFWorkflowTypes": [Any](),
            "WFWorkflowInputContentItemClasses": [Any](),
            "WFWorkflowActions": [
                [
                    "WFWorkflowActionIdentifier": "is.workflow.actions.downloadurl",
                    "WFWorkflowActionParameters": ["WFURL": link.absoluteString, "WFHTTPMethod": "GET"],
                ],
                [
                    "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
                    "WFWorkflowActionParameters": [
                        "WFNotificationActionTitle": "Waking the Mac",
                        "WFNotificationActionBody": "It checks every 5 minutes while asleep.",
                        "WFNotificationActionSound": false,
                    ],
                ],
            ],
        ]
    }

    // The AirDrop window would open behind the panel, so the panel closes first.
    @MainActor static func airDrop(_ file: URL) {
        NotificationCenter.default.post(name: .simulantPanelShouldClose, object: nil)
        NSApp.activate()
        NSSharingService(named: .sendViaAirDrop)?.perform(withItems: [file])
    }

    // Shortcuts asks to add it. With iCloud sync on in Shortcuts, it then reaches the iPhone too.
    @MainActor static func addHere(_ file: URL) {
        NotificationCenter.default.post(name: .simulantPanelShouldClose, object: nil)
        NSWorkspace.shared.open(file)
    }

    @MainActor static func showInFinder(_ file: URL) {
        NotificationCenter.default.post(name: .simulantPanelShouldClose, object: nil)
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
}
