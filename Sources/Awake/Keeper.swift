import AppKit
import IOKit.pwr_mgt
import Network
import Observation

@MainActor @Observable
final class Keeper {
    private(set) var isAwake = false
    private(set) var lidClosedOK = false
    private(set) var lidNote: String?
    private(set) var sleepLeftOff = false
    private(set) var wifiOK = true
    private(set) var onHotspot = false
    private(set) var hotspotAutoJoin = Keeper.readHotspotAutoJoin()
    var fixesWifi = UserDefaults.standard.object(forKey: "fixesWifi") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fixesWifi, forKey: "fixesWifi") }
    }
    let batteryLimit = 20

    private var assertionID: IOPMAssertionID = 0
    private let flagURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/Awake.lid-guard")
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var wifiLostSince: Date?
    private var lastWifiFix = Date.distantPast

    var statusLine: String {
        if lidClosedOK { return "Awake, also with the lid closed" }
        if isAwake { return "Awake while the lid is open" }
        return "Mac can sleep"
    }

    init() {
        sleepLeftOff = Self.sleepIsDisabled()
        try? FileManager.default.removeItem(at: flagURL)
        if UserDefaults.standard.bool(forKey: "isAwake") { setAwake(true) }

        wifiMonitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            let hotspot = ok && path.isExpensive
            Task { @MainActor in self?.wifiChanged(ok, hotspot: hotspot) }
        }
        wifiMonitor.start(queue: .main)

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [flagURL] _ in
            try? FileManager.default.removeItem(at: flagURL)
        }

        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                self.tick()
            }
        }
    }

    func setAwake(_ on: Bool) {
        if on, assertionID == 0 {
            IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Agents are running" as CFString, &assertionID)
        } else if !on {
            setLidClosed(false)
            if assertionID != 0 {
                IOPMAssertionRelease(assertionID)
                assertionID = 0
            }
        }
        isAwake = on
        UserDefaults.standard.set(on, forKey: "isAwake")
    }

    func setLidClosed(_ on: Bool) {
        guard on else {
            try? FileManager.default.removeItem(at: flagURL)
            lidClosedOK = false
            return
        }
        lidNote = nil
        FileManager.default.createFile(atPath: flagURL.path, contents: nil)
        guard Self.startLidGuard(flag: flagURL.path, pid: ProcessInfo.processInfo.processIdentifier, batteryLimit: batteryLimit) else {
            try? FileManager.default.removeItem(at: flagURL)
            return
        }
        setAwake(true)
        lidClosedOK = true
        sleepLeftOff = false
    }

    func allowSleepAgain() {
        if Self.runAsAdmin("/usr/bin/pmset -a disablesleep 0", prompt: "Awake needs your password to let the Mac sleep again.") {
            sleepLeftOff = Self.sleepIsDisabled()
        }
    }

    private func tick() {
        hotspotAutoJoin = Self.readHotspotAutoJoin()
        if lidClosedOK, !FileManager.default.fileExists(atPath: flagURL.path) {
            lidClosedOK = false
            lidNote = "Lid mode stopped: battery was low"
        }
        if fixesWifi, isAwake, !wifiOK, let since = wifiLostSince,
           Date().timeIntervalSince(since) > 60, Date().timeIntervalSince(lastWifiFix) > 300 {
            lastWifiFix = Date()
            Task.detached { Self.restartWifi() }
        }
    }

    func openWifiSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func readHotspotAutoJoin() -> Bool {
        let path = "/Library/Preferences/SystemConfiguration/com.apple.airport.preferences.plist"
        let prefs = NSDictionary(contentsOfFile: path)
        return prefs?["AutoHotspotMode"] as? String == "Automatic"
    }

    private func wifiChanged(_ ok: Bool, hotspot: Bool) {
        wifiOK = ok
        onHotspot = hotspot
        wifiLostSince = ok ? nil : (wifiLostSince ?? Date())
    }

    // Runs as root until the flag file is gone, Awake quits or the battery is low, then always turns sleep back on.
    private static func startLidGuard(flag: String, pid: Int32, batteryLimit: Int) -> Bool {
        let script = """
        flag="$1"; pid="$2"; limit="$3"; \
        /usr/bin/pmset -a disablesleep 1; \
        while [ -e "$flag" ] && /bin/kill -0 "$pid" 2>/dev/null; do \
        batt=$(/usr/bin/pmset -g batt); \
        case "$batt" in *"Battery Power"*) \
        pct=$(printf '%s' "$batt" | /usr/bin/grep -Eo '[0-9]+%' | /usr/bin/head -1 | /usr/bin/tr -d %); \
        if [ -n "$pct" ] && [ "$pct" -le "$limit" ]; then break; fi;; esac; \
        /bin/sleep 5; \
        done; \
        /usr/bin/pmset -a disablesleep 0; \
        /bin/rm -f "$flag"
        """
        let command = "/usr/bin/nohup /bin/sh -c \(shellQuote(script)) awake-guard \(shellQuote(flag)) \(pid) \(batteryLimit) >/dev/null 2>&1 &"
        return runAsAdmin(command, prompt: "Awake needs your password to keep the Mac awake with the lid closed.")
    }

    private static func runAsAdmin(_ command: String, prompt: String) -> Bool {
        let source = "do shell script \(appleScriptQuote(command)) with prompt \(appleScriptQuote(prompt)) with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil
    }

    private static func sleepIsDisabled() -> Bool {
        run("/usr/bin/pmset", ["-g"]).split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.first == "SleepDisabled" && parts.last == "1"
        }
    }

    nonisolated private static func restartWifi() {
        let ports = run("/usr/sbin/networksetup", ["-listallhardwareports"]).components(separatedBy: "\n")
        guard let index = ports.firstIndex(where: { $0.hasSuffix(": Wi-Fi") }), index + 1 < ports.count,
              let device = ports[index + 1].components(separatedBy: "Device: ").last, !device.isEmpty else { return }
        run("/usr/sbin/networksetup", ["-setairportpower", device, "off"])
        Thread.sleep(forTimeInterval: 3)
        run("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
    }

    nonisolated private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func appleScriptQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

@discardableResult
func run(_ path: String, _ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}
