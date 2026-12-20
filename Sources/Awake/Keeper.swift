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
    private(set) var wakesRemotely = false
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
        // The topic is part of the helper's settings, so it is made before the helper is installed and turning on Wake from iPhone needs no password.
        if Self.wakeTopic == nil {
            UserDefaults.standard.set("awake-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), forKey: "wakeTopic")
        }
        lidClosedOK = Self.helperIsInstalled() && FileManager.default.fileExists(atPath: Self.lidFlag.path)
        wakesRemotely = Self.helperIsInstalled() && Self.wakeTopic != nil && FileManager.default.fileExists(atPath: Self.remoteFlag.path)
        sleepLeftOff = !lidClosedOK && Self.sleepIsDisabled()
        if lidClosedOK || UserDefaults.standard.bool(forKey: "isAwake") {
            setAwake(true)
        }
        // Lid mode or waking from the iPhone is on but the helper is missing or from an older Awake, so it is installed again. That asks for the password.
        if !Self.helperIsInstalled() {
            if FileManager.default.fileExists(atPath: Self.lidFlag.path) {
                setLidClosed(true)
            } else if FileManager.default.fileExists(atPath: Self.remoteFlag.path) {
                setWakesRemotely(true)
            }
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
        withHelper { [weak self] installed in
            guard let self else { return }
            if installed {
                self.turnOnLidMode()
            } else {
                try? FileManager.default.removeItem(at: Self.lidFlag)
                self.lidNote = "Lid mode could not start."
            }
        }
    }

    // The sleeping Mac wakes every 5 minutes and asks ntfy.sh whether the wake link was opened. If it was, the helper keeps the Mac awake and Awake turns lid mode on.
    func setWakesRemotely(_ on: Bool) {
        guard on else {
            try? FileManager.default.removeItem(at: Self.remoteFlag)
            wakesRemotely = false
            return
        }
        guard !isAsking, !wakesRemotely else { return }
        guard FileManager.default.createFile(atPath: Self.remoteFlag.path, contents: nil) else { return }
        withHelper { [weak self] installed in
            guard let self else { return }
            if installed {
                self.wakesRemotely = true
            } else {
                try? FileManager.default.removeItem(at: Self.remoteFlag)
            }
        }
    }

    var wakeLink: URL? {
        Self.wakeTopic.flatMap { URL(string: "https://ntfy.sh/\($0)/trigger") }
    }

    // Only installing or updating the root helper asks for the password.
    private func withHelper(_ done: @escaping @MainActor (Bool) -> Void) {
        guard !Self.helperIsInstalled() else {
            done(true)
            return
        }
        isAsking = true
        Task {
            let installed = await Task.detached { Self.installHelper() }.value
            isAsking = false
            done(installed)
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
        if let request = Self.wakeRequest(), request != UserDefaults.standard.string(forKey: "lastWakeRequest") {
            UserDefaults.standard.set(request, forKey: "lastWakeRequest")
            if wakesRemotely, !lidClosedOK, Self.helperIsInstalled() {
                turnOnLidMode()
            }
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
    nonisolated static let remoteFlag = folder.appending(path: "remote-wake")
    nonisolated private static let helperLabel = "local.awake.lidguard"
    nonisolated private static let helperFolder = "/Library/Application Support/Awake"
    nonisolated private static let helperScriptPath = helperFolder + "/lid-guard.sh"
    nonisolated private static let helperPlistPath = "/Library/LaunchDaemons/\(helperLabel).plist"
    nonisolated private static let wakeRequestPath = helperFolder + "/wake-request"

    nonisolated private static var wakeTopic: String? {
        UserDefaults.standard.string(forKey: "wakeTopic").flatMap { $0.isEmpty ? nil : $0 }
    }

    // The ID of the last wake link message the helper saw.
    nonisolated private static func wakeRequest() -> String? {
        guard let text = try? String(contentsOfFile: wakeRequestPath, encoding: .utf8) else { return nil }
        return text.split(separator: " ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // Runs as root from launchd, also after a restart.
    // Lid mode: while the lid mode file exists (or a wake link was opened in the last 10 minutes), Awake runs and the battery is above the limit, it turns sleep off. Otherwise it turns sleep back on if it was the one that turned it off. Awake may be gone for 30 seconds, so an update does not stop lid mode.
    // Wake from iPhone: while the remote wake file exists, it keeps a wake scheduled 5 minutes ahead. After each wake it asks ntfy.sh for new messages on the topic and, if the link was opened, keeps the Mac awake and wakes it fully.
    // It never writes to the user's files, only checks whether they exist.
    nonisolated private static let helperScript = """
    #!/bin/sh
    flag="$1"; uid="$2"; limit="$3"; topic="$4"; remote="$5"
    dir="/Library/Application Support/Awake"; request="$dir/wake-request"; logfile="$dir/helper.log"
    held=0; gone=0; sched=""; fresh=0; quiet=0; last=$(/bin/date +%s)
    case "$topic" in *[!A-Za-z0-9_-]*) topic="";; esac
    disabled() { /usr/bin/pmset -g | /usr/bin/grep -Eq 'SleepDisabled[[:space:]]+1'; }
    log() {
        [ "$(/usr/bin/stat -f %z "$logfile" 2>/dev/null || echo 0)" -gt 200000 ] && /bin/mv -f "$logfile" "$logfile.old"
        echo "$(/bin/date '+%F %T') $*" >> "$logfile"
    }
    stamp() { /bin/date -r "$1" '+%m/%d/%y %H:%M:%S'; }
    unschedule() {
        [ -n "$sched" ] && [ "$sched" -gt "$(/bin/date +%s)" ] && /usr/bin/pmset schedule cancel wake "$(stamp "$sched")" >/dev/null 2>&1
        sched=""
    }
    schedule() {
        now=$(/bin/date +%s)
        if [ -z "$sched" ] || [ $((sched - now)) -lt 120 ]; then
            unschedule
            sched=$((now + 300))
            /usr/bin/pmset schedule wake "$(stamp "$sched")" >/dev/null 2>&1 || sched=""
        fi
    }
    poll() {
        since=$(/usr/bin/awk '{print $2}' "$request" 2>/dev/null)
        case "$since" in ""|*[!A-Za-z0-9]*) since=$(( $(/bin/date +%s) - 600 ));; esac
        out=$(/usr/bin/curl -fsS --max-time 8 "https://ntfy.sh/$topic/json?poll=1&since=$since" 2>/dev/null) || return 1
        id=$(printf '%s\\n' "$out" | /usr/bin/grep '"event":"message"' | /usr/bin/tail -1 | /usr/bin/grep -Eo '"id":"[A-Za-z0-9]+"' | /usr/bin/cut -d'"' -f4)
        [ -n "$id" ] || return 0
        echo "$(/bin/date +%s) $id" > "$request"
        log "wake link opened ($id)"
        /usr/bin/caffeinate -u -t 5 >/dev/null 2>&1 &
        return 0
    }
    requested() {
        t=$(/usr/bin/awk '{print $1}' "$request" 2>/dev/null)
        case "$t" in ""|*[!0-9]*) return 1;; esac
        [ $(( $(/bin/date +%s) - t )) -lt 600 ]
    }
    disabled && held=1
    trap 'unschedule; [ "$held" = 1 ] && /usr/bin/pmset -a disablesleep 0; exit 0' INT TERM HUP
    while :; do
        now=$(/bin/date +%s)
        if [ $((now - last)) -gt 30 ] && [ -n "$topic" ] && [ -e "$remote" ]; then
            log "woke after $((now - last))s asleep"
            fresh=6
            /usr/bin/caffeinate -i -t 30 >/dev/null 2>&1 &
        fi
        last=$now
        if [ -n "$topic" ] && [ -e "$remote" ]; then
            schedule
            if [ "$fresh" -gt 0 ] || [ "$quiet" -ge 6 ]; then
                quiet=0
                if poll; then fresh=0; else [ "$fresh" -gt 0 ] && fresh=$((fresh - 1)); fi
            else
                quiet=$((quiet + 1))
            fi
        elif [ -n "$sched" ]; then
            unschedule
        fi
        want=0
        if [ -e "$flag" ] || requested; then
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
            "ProgramArguments": ["/bin/sh", helperScriptPath, lidFlag.path, String(getuid()), String(lowBattery), wakeTopic ?? "", remoteFlag.path],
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
        return runAsAdmin(command, prompt: "Awake needs your password to install its helper, which keeps the Mac awake with the lid closed and wakes it from your iPhone, also after a restart.") && helperIsInstalled()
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
