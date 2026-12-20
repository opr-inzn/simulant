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
    let batteryLimit = 20

    private var assertionID: IOPMAssertionID = 0
    private var flagURL: URL?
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
        Self.removeAllFlags()
        sleepLeftOff = Self.sleepIsDisabled()
        if UserDefaults.standard.bool(forKey: "isAwake") { setAwake(true) }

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

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            Self.removeAllFlags()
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

    func setLidClosed(_ on: Bool) {
        guard on else {
            if let flagURL { try? FileManager.default.removeItem(at: flagURL) }
            flagURL = nil
            lidClosedOK = false
            return
        }
        guard !isAsking, !lidClosedOK else { return }
        lidNote = nil
        let flag = Self.folder.appending(path: "lid-guard-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: flag.path, contents: nil) else {
            lidNote = "Lid mode could not start."
            return
        }
        isAsking = true
        let pid = ProcessInfo.processInfo.processIdentifier
        let limit = batteryLimit
        Task {
            let started = await Task.detached { Self.startLidGuard(flag: flag.path, pid: pid, batteryLimit: limit) }.value
            isAsking = false
            guard started, FileManager.default.fileExists(atPath: flag.path) else {
                try? FileManager.default.removeItem(at: flag)
                return
            }
            flagURL = flag
            setAwake(true)
            lidClosedOK = true
            sleepLeftOff = false
        }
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
        if lidClosedOK, let flagURL, !FileManager.default.fileExists(atPath: flagURL.path) {
            self.flagURL = nil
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

    nonisolated private static func removeAllFlags() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix("lid-guard-") {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    // Runs as root until its flag file is gone, Awake quits or the battery is low, then always turns sleep back on, also when it is killed.
    nonisolated private static func startLidGuard(flag: String, pid: Int32, batteryLimit: Int) -> Bool {
        let script = """
        flag="$1"; pid="$2"; limit="$3"; \
        started="$(/bin/ps -p "$pid" -o lstart= 2>/dev/null)"; \
        [ -n "$started" ] || exit 0; \
        cleanup() { /usr/bin/pmset -a disablesleep 0; /bin/rm -f "$flag"; }; \
        trap 'cleanup; exit 0' INT TERM HUP; \
        while [ -e "$flag" ] && [ "$(/bin/ps -p "$pid" -o lstart= 2>/dev/null)" = "$started" ]; do \
        /usr/bin/pmset -g | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+1' || /usr/bin/pmset -a disablesleep 1; \
        batt=$(/usr/bin/pmset -g batt); \
        case "$batt" in *"Battery Power"*) \
        pct=$(printf '%s' "$batt" | /usr/bin/grep -Eo '[0-9]+%' | /usr/bin/head -1 | /usr/bin/tr -d %); \
        if [ -n "$pct" ] && [ "$pct" -le "$limit" ]; then break; fi;; esac; \
        /bin/sleep 5 & wait $!; \
        done; \
        cleanup
        """
        let command = "/usr/bin/nohup /bin/sh -c \(shellQuote(script)) awake-guard \(shellQuote(flag)) \(pid) \(batteryLimit) >/dev/null 2>&1 &"
        return runAsAdmin(command, prompt: "Awake needs your password to keep the Mac awake with the lid closed.")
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
