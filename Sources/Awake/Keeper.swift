import AppKit
import IOKit.pwr_mgt
import Network
import Observation

@MainActor @Observable
final class Keeper {
    private(set) var isAwake = false
    private(set) var lidClosedOK = false
    private(set) var isAsking = false
    private(set) var lidNote: String?
    private(set) var sleepLeftOff = false
    private(set) var wifiOK = true
    var fixesWifi = UserDefaults.standard.object(forKey: "fixesWifi") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fixesWifi, forKey: "fixesWifi") }
    }
    // Lid mode stops at this battery percentage.
    nonisolated static let lowBattery = 20

    private var assertionID: IOPMAssertionID = 0
    private var internetOK = true
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let internetMonitor = NWPathMonitor()
    private var wifiLostSince: Date?
    private var lastWifiFix = Date.distantPast
    nonisolated private static let folder: URL = {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Awake")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    init() {
        Self.removeOldGuardFiles()
        lidClosedOK = Self.helperIsInstalled() && FileManager.default.fileExists(atPath: Self.lidFlag.path)
        sleepLeftOff = !lidClosedOK && Self.sleepIsDisabled()
        if lidClosedOK || UserDefaults.standard.bool(forKey: "isAwake") {
            setAwake(true)
        }
        // Lid mode is on but the helper is missing or from an older Awake, so it is installed again. That asks for the password.
        if !lidClosedOK, FileManager.default.fileExists(atPath: Self.lidFlag.path) {
            setLidClosed(true)
        }

        wifiMonitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.wifiChanged(ok) }
        }
        wifiMonitor.start(queue: .main)
        internetMonitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.internetOK = ok }
        }
        internetMonitor.start(queue: .main)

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
            let result = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Agents are running" as CFString, &assertionID)
            guard result == kIOReturnSuccess else {
                assertionID = 0
                return
            }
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

    // Lid mode is a file the root helper watches, so it lasts through updates and restarts. Only installing the helper asks for the password.
    func setLidClosed(_ on: Bool) {
        guard on else {
            try? FileManager.default.removeItem(at: Self.lidFlag)
            lidClosedOK = false
            return
        }
        guard !isAsking, !lidClosedOK else { return }
        lidNote = nil
        guard !Self.helperIsInstalled() else {
            turnOnLidMode()
            return
        }
        isAsking = true
        Task {
            let installed = await Task.detached { Self.installHelper() }.value
            isAsking = false
            if installed {
                turnOnLidMode()
            } else {
                try? FileManager.default.removeItem(at: Self.lidFlag)
                lidNote = "Lid mode could not start."
            }
        }
    }

    private func turnOnLidMode() {
        guard FileManager.default.createFile(atPath: Self.lidFlag.path, contents: nil) else {
            lidNote = "Lid mode could not start."
            return
        }
        setAwake(true)
        lidClosedOK = true
        sleepLeftOff = false
    }

    func allowSleepAgain() {
        guard !isAsking else { return }
        isAsking = true
        Task {
            _ = await Task.detached { Self.runAsAdmin("/usr/bin/pmset -a disablesleep 0", prompt: "Awake needs your password to let the Mac sleep again.") }.value
            isAsking = false
            sleepLeftOff = Self.sleepIsDisabled()
        }
    }

    private func tick() {
        if lidClosedOK, !FileManager.default.fileExists(atPath: Self.lidFlag.path) {
            lidClosedOK = false
            lidNote = "Lid mode stopped: battery was low"
        }
        if sleepLeftOff, !lidClosedOK {
            sleepLeftOff = Self.sleepIsDisabled()
        }
        if fixesWifi, isAwake, !wifiOK, !internetOK, let since = wifiLostSince,
           Date().timeIntervalSince(since) > 60, Date().timeIntervalSince(lastWifiFix) > 300 {
            lastWifiFix = Date()
            Task.detached { await Self.restartWifi() }
        }
    }

    private func wifiChanged(_ ok: Bool) {
        wifiOK = ok
        wifiLostSince = ok ? nil : (wifiLostSince ?? Date())
    }

    nonisolated static let lidFlag = folder.appending(path: "lid-mode")
    nonisolated private static let helperLabel = "local.awake.lidguard"
    nonisolated private static let helperFolder = "/Library/Application Support/Awake"
    nonisolated private static let helperScriptPath = helperFolder + "/lid-guard.sh"
    nonisolated private static let helperPlistPath = "/Library/LaunchDaemons/\(helperLabel).plist"

    // Runs as root from launchd, also after a restart. While the lid mode file exists, Awake runs and the battery is above the limit, it turns sleep off. Otherwise it turns sleep back on if it was the one that turned it off. Awake may be gone for 30 seconds, so an update does not stop lid mode.
    nonisolated private static let helperScript = """
    #!/bin/sh
    flag="$1"; uid="$2"; limit="$3"; held=0; gone=0
    disabled() { /usr/bin/pmset -g | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+1'; }
    disabled && held=1
    trap '[ "$held" = 1 ] && /usr/bin/pmset -a disablesleep 0; exit 0' INT TERM HUP
    while :; do
        want=0
        if [ -e "$flag" ]; then
            if /usr/bin/pgrep -u "$uid" -x Awake >/dev/null; then gone=0; else gone=$((gone + 5)); fi
            [ "$gone" -lt 30 ] && want=1
            batt=$(/usr/bin/pmset -g batt)
            case "$batt" in *"Battery Power"*)
                pct=$(printf '%s' "$batt" | /usr/bin/grep -Eo '[0-9]+%' | /usr/bin/head -1 | /usr/bin/tr -d %)
                if [ -n "$pct" ] && [ "$pct" -le "$limit" ]; then want=0; /bin/rm -f "$flag"; fi;;
            esac
        else
            gone=0
        fi
        if [ "$want" = 1 ]; then
            disabled || /usr/bin/pmset -a disablesleep 1
            held=1
        elif [ "$held" = 1 ]; then
            /usr/bin/pmset -a disablesleep 0
            held=0
        fi
        /bin/sleep 5 & wait $!
    done

    """

    nonisolated private static func helperPlist() -> Data {
        let plist: [String: Any] = [
            "Label": helperLabel,
            "ProgramArguments": ["/bin/sh", helperScriptPath, lidFlag.path, String(getuid()), String(lowBattery)],
            "RunAtLoad": true,
            "KeepAlive": true,
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }

    nonisolated private static func helperIsInstalled() -> Bool {
        FileManager.default.contents(atPath: helperScriptPath) == Data(helperScript.utf8)
            && FileManager.default.contents(atPath: helperPlistPath) == helperPlist()
    }

    nonisolated private static func installHelper() -> Bool {
        let staging = FileManager.default.temporaryDirectory.appending(path: "awake-helper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data(helperScript.utf8).write(to: staging.appending(path: "lid-guard.sh"))
            try helperPlist().write(to: staging.appending(path: "helper.plist"))
        } catch {
            return false
        }
        let command = [
            "/usr/bin/install -d -o root -g wheel -m 755 \(shellQuote(helperFolder))",
            "/usr/bin/install -o root -g wheel -m 644 \(shellQuote(staging.appending(path: "lid-guard.sh").path)) \(shellQuote(helperScriptPath))",
            "/usr/bin/install -o root -g wheel -m 644 \(shellQuote(staging.appending(path: "helper.plist").path)) \(shellQuote(helperPlistPath))",
            "{ /bin/launchctl bootout system/\(helperLabel) 2>/dev/null; /bin/sleep 1; true; }",
            "/bin/launchctl bootstrap system \(shellQuote(helperPlistPath))",
        ].joined(separator: " && ")
        return runAsAdmin(command, prompt: "Awake needs your password once to keep the Mac awake with the lid closed, also after a restart.") && helperIsInstalled()
    }

    // Lid guards from earlier versions of Awake used one file each.
    nonisolated private static func removeOldGuardFiles() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix("lid-guard-") {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    nonisolated private static func runAsAdmin(_ command: String, prompt: String) -> Bool {
        let source = "do shell script \(appleScriptQuote(command)) with prompt \(appleScriptQuote(prompt)) with administrator privileges"
        return runStatus("/usr/bin/osascript", ["-e", source]) == 0
    }

    nonisolated private static func sleepIsDisabled() -> Bool {
        run("/usr/bin/pmset", ["-g"]).split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.first == "SleepDisabled" && parts.last == "1"
        }
    }

    nonisolated private static func restartWifi() async {
        let ports = run("/usr/sbin/networksetup", ["-listallhardwareports"]).components(separatedBy: "\n")
        guard let index = ports.firstIndex(where: { $0.hasSuffix(": Wi-Fi") }), index + 1 < ports.count,
              ports[index + 1].hasPrefix("Device: ") else { return }
        let device = String(ports[index + 1].dropFirst("Device: ".count)).trimmingCharacters(in: .whitespaces)
        guard !device.isEmpty, run("/usr/sbin/networksetup", ["-getairportpower", device]).contains(": On") else { return }
        run("/usr/sbin/networksetup", ["-setairportpower", device, "off"])
        try? await Task.sleep(for: .seconds(3))
        run("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
    }

    nonisolated private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated private static func appleScriptQuote(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"" + escaped + "\""
    }
}

@discardableResult
func run(_ path: String, _ arguments: [String]) -> String {
    runProcess(path, arguments).output
}

func runStatus(_ path: String, _ arguments: [String]) -> Int32 {
    runProcess(path, arguments).status
}

private func runProcess(_ path: String, _ arguments: [String]) -> (output: String, status: Int32) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return ("", -1) }
    let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
    process.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
}
