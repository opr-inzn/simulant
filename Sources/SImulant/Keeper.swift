import AppKit
import CryptoKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Network
import Observation
import Synchronization

@MainActor @Observable
final class Keeper {
    private(set) var isAwake = false
    // With the lid closed the Mac stays awake while an agent works and sleeps otherwise. "Stay awake" is only about the open lid.
    private(set) var lidForAgents = false
    private(set) var isAsking = false
    private(set) var lidNote: String?
    private(set) var sleepLeftOff = false
    private(set) var sleepDisabled = false
    private(set) var wifiOK = true
    private(set) var wakesRemotely = false
    @ObservationIgnored var isPanelOpen = false
    // An update opens SImulant again right away, so quitting for it leaves lid mode and Wake from iPhone on.
    static var isRelaunching = false
    // The Wi-Fi device while a reconnect has it turned off.
    nonisolated private static let wifiTurnedOff = Mutex<String?>(nil)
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
    private let agentsWork: @MainActor () -> Bool
    private(set) var lastWork = Date.distantPast
    // SImulant made the lid mode file and expects it to be there.
    private(set) var flagMade = false
    // Sleep is off with the lid closed, because of the lid mode file or a wake link.
    private(set) var holding = false
    // When the wake link opened on the iPhone stops keeping the Mac awake.
    private(set) var wakeLinkEnds: Date?
    // Other apps that ask macOS to skip idle sleep, for the panel.
    private(set) var otherHolders: [String] = []
    // Opening it on the iPhone wakes the Mac.
    private(set) var wakeLink: URL?
    // Why the wake link is still the old one.
    private(set) var wakeLinkNote: String?
    private var sleepsWhenFree = false
    // Wakes Keeper when the agent grace or a wake link ends, so the panel's countdown changes at 0:00 instead of at the next tick.
    @ObservationIgnored private var nextChange: Task<Void, Never>?
    @ObservationIgnored private var agentsWereWorking = false
    // Agents pause between steps, so agent lid mode lasts this long after the last one stopped working.
    nonisolated static let agentGrace: TimeInterval = 120
    // The lid mode file holds this text while an agent works. Earlier versions of SImulant left it empty, and SImulant replaces such a file.
    nonisolated private static let agentsMark = "agents"
    nonisolated private static let folder: URL = {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/SImulant")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    init(agentsWork: @escaping @MainActor () -> Bool) {
        self.agentsWork = agentsWork
        Self.removeOldGuardFiles()
        // The topics are part of the helper's settings, so they are made before the helper is installed and turning on Wake from iPhone needs no password.
        // The alert topic is random too, not named after the wake topic, so the one the iPhone subscribes to cannot wake the Mac.
        let isAnotherMac = Self.makeTopics(machine: Self.machineID())
        // SImulant ended in the middle of a reset. Unless the installed helper still has the old topic, the new one counts, so a link that was given up never comes back.
        if let new = Self.topic("pendingWakeTopic"), !Self.helperKnows(Self.wakeTopic) {
            UserDefaults.standard.set(new, forKey: "wakeTopic")
            UserDefaults.standard.removeObject(forKey: "pendingWakeTopic")
        }
        wakeLink = Self.wakeTopic.flatMap(Self.link)
        // Quitting removes the remote wake file, so the setting is saved apart from it and makes the file again here.
        if let saved = UserDefaults.standard.object(forKey: "wakesRemotely") as? Bool {
            if saved { FileManager.default.createFile(atPath: Self.remoteFlag.path, contents: nil) }
        } else {
            UserDefaults.standard.set(FileManager.default.fileExists(atPath: Self.remoteFlag.path), forKey: "wakesRemotely")
        }
        let flag = Self.lidFlagText()
        let installed = Self.helperIsInstalled()
        if let saved = UserDefaults.standard.object(forKey: "lidForAgents") as? Bool {
            lidForAgents = saved
        } else if let mode = UserDefaults.standard.string(forKey: "lidMode") {
            // A lid mode menu of an earlier version. Its "Always stay awake" is gone, so it becomes the agent mode.
            lidForAgents = mode != "sleep"
        } else if let agentLid = UserDefaults.standard.object(forKey: "agentLid") as? Bool {
            // The agent switch of an earlier version, next to the lid switch that made an empty file.
            lidForAgents = agentLid || flag != nil
        } else {
            // Without the helper this would ask for the password at launch, so a new Mac starts with the lid closed meaning sleep.
            lidForAgents = flag != nil || installed
        }
        UserDefaults.standard.set(lidForAgents, forKey: "lidForAgents")
        for key in ["lidMode", "agentLid", "lastWakeRequest"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        // SImulant restarted while agent lid mode was on, so the agents get the usual time to show up again.
        if flag == Self.agentsMark { lastWork = Date() }
        flagMade = installed && flag != nil
        wakeLinkEnds = Self.wakeLinkEnd()
        holding = flagMade || wakeLinkEnds != nil
        // SImulant may have quit after the Mac stopped holding but before it slept, so the first tick checks the lid.
        sleepsWhenFree = !holding
        wakesRemotely = installed && Self.wakeTopic != nil && FileManager.default.fileExists(atPath: Self.remoteFlag.path)
        sleepDisabled = Self.sleepIsDisabled()
        sleepLeftOff = !holding && sleepDisabled
        if UserDefaults.standard.bool(forKey: "isAwake") {
            setAwake(true)
        }
        // Lid mode or waking from the iPhone is on but the helper is missing or from an older SImulant, so it is installed again. That asks for the password.
        if !installed {
            if lidForAgents {
                lidForAgents = false
                setLidForAgents(true)
            } else if FileManager.default.fileExists(atPath: Self.remoteFlag.path) {
                setWakesRemotely(true)
            }
        }
        if isAnotherMac, UserDefaults.standard.bool(forKey: "wakesRemotely") {
            wakeLinkNote = "This Mac has its own wake link now. Add its shortcut to your iPhone."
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
        watchAgents()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.undoAll() }
        }

        Task { [weak self] in
            let names = await Task.detached { Self.otherAppsKeepingAwake() }.value
            guard let self, names != self.otherHolders else { return }
            self.otherHolders = names
        }

        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(10), tolerance: .seconds(2))
                guard let self else { return }
                self.tick()
            }
        }
    }

    // Nothing SImulant set outlasts it. The settings are saved, so the next launch sets it all again.
    // Without the files the helper lets the Mac sleep and stops waking it. macOS drops the Stay awake assertion itself.
    private func undoAll() {
        if let device = Self.wifiTurnedOff.withLock({ $0 }) {
            run("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
        }
        guard !Self.isRelaunching else { return }
        for file in [Self.lidFlag, Self.remoteFlag] { try? FileManager.default.removeItem(at: file) }
    }

    func setAwake(_ on: Bool) {
        if on, assertionID == 0 {
            let result = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Stay awake is on" as CFString, &assertionID)
            guard result == kIOReturnSuccess else {
                assertionID = 0
                return
            }
        } else if !on {
            if assertionID != 0 {
                IOPMAssertionRelease(assertionID)
                assertionID = 0
            }
        }
        isAwake = on
        UserDefaults.standard.set(on, forKey: "isAwake")
    }

    // Agent lid mode works through a file the root helper watches, so it lasts through updates and restarts. Only installing the helper asks for the password.
    func setLidForAgents(_ on: Bool) {
        guard !isAsking else { return }
        lidNote = nil
        guard on else {
            saveLidForAgents(false)
            updateLid()
            return
        }
        withHelper { [weak self] installed in
            guard let self else { return }
            if installed {
                self.saveLidForAgents(true)
                // Installing the helper at launch also starts Wake from iPhone if its file is there.
                self.wakesRemotely = Self.wakeTopic != nil && FileManager.default.fileExists(atPath: Self.remoteFlag.path)
            } else {
                // Saved off as well, or every launch asks for the password again.
                self.saveLidForAgents(false)
                self.lidNote = "Lid mode could not start."
                // Its switch shows off too, so an older helper that is still there must not go on asking ntfy.sh, maybe for another Mac's link.
                self.setWakesRemotely(false)
            }
            self.updateLid()
        }
    }

    // An agent that starts should turn lid mode on right away, not at the next tick, because the lid may close soon after.
    private func watchAgents() {
        withObservationTracking {
            agentsWereWorking = agentsWork()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // The agents worked until this change, so the 2 minutes of grace start now, not at the last tick.
                if self.agentsWereWorking { self.lastWork = Date() }
                if self.lidForAgents { self.updateLid() }
                self.watchAgents()
            }
        }
    }

    private func saveLidForAgents(_ on: Bool) {
        lidForAgents = on
        UserDefaults.standard.set(on, forKey: "lidForAgents")
    }

    // Makes the lid mode file match the lid mode. When nothing keeps the Mac awake any more and its lid is closed, it sleeps.
    private func updateLid() {
        guard !isAsking else { return }
        let now = Date()
        if agentsWork() { lastWork = now }
        let flag = Self.lidFlagText()
        if flag == nil { flagMade = false }
        let wantsLid = lidForAgents && now.timeIntervalSince(lastWork) < Self.agentGrace
        // At the battery limit the helper lets the Mac sleep. It never touches the person's files, so SImulant removes its lid mode file itself.
        let batteryLow = wantsLid && Self.batteryIsLow()
        if wantsLid, !batteryLow {
            if flag == Self.agentsMark {
                flagMade = true
            } else if Self.helperIsInstalled(), FileManager.default.createFile(atPath: Self.lidFlag.path, contents: Data(Self.agentsMark.utf8)) {
                flagMade = true
            }
        } else if flag != nil {
            try? FileManager.default.removeItem(at: Self.lidFlag)
            flagMade = false
        }
        if batteryLow {
            lidNote = Self.lowBatteryNote
        } else if lidNote == Self.lowBatteryNote {
            lidNote = nil
        }
        let linkEnds = Self.wakeLinkEnd()
        if linkEnds != wakeLinkEnds { wakeLinkEnds = linkEnds }
        let holds = flagMade || linkEnds != nil
        if holding, !holds { sleepsWhenFree = true }
        if holds { sleepsWhenFree = false }
        if holding != holds { holding = holds }
        let disabled = Self.sleepIsDisabled()
        if sleepDisabled != disabled { sleepDisabled = disabled }
        // The helper turns sleep back on within 5 seconds. A Mac whose closed lid would put it to sleep then sleeps right away.
        if sleepsWhenFree, !disabled {
            sleepsWhenFree = false
            if Self.closedLidSleeps() { Task.detached { run("/usr/bin/pmset", ["sleepnow"]) } }
        }
        scheduleNextChange(now: now)
    }

    private func scheduleNextChange(now: Date) {
        nextChange?.cancel()
        nextChange = nil
        var ends: [Date] = []
        if flagMade, !agentsWork() { ends.append(lastWork.addingTimeInterval(Self.agentGrace)) }
        if let wakeLinkEnds { ends.append(wakeLinkEnds) }
        guard let end = ends.min(), end > now else { return }
        nextChange = Task { [weak self] in
            try? await Task.sleep(for: .seconds(end.timeIntervalSince(Date()) + 0.05), tolerance: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            self.refresh()
        }
    }

    private static let lowBatteryNote = "Lid mode paused: battery is low."

    // The sleeping Mac wakes every 5 minutes and asks ntfy.sh whether the wake link was opened. If it was, the helper keeps the Mac awake for 10 minutes so an agent can start. After that the lid mode decides again.
    func setWakesRemotely(_ on: Bool) {
        wakeLinkNote = nil
        guard on else {
            try? FileManager.default.removeItem(at: Self.remoteFlag)
            UserDefaults.standard.set(false, forKey: "wakesRemotely")
            wakesRemotely = false
            return
        }
        guard !isAsking, !wakesRemotely else { return }
        guard FileManager.default.createFile(atPath: Self.remoteFlag.path, contents: nil) else { return }
        withHelper { [weak self] installed in
            guard let self else { return }
            // Saved off as well, or every launch asks for the password again.
            UserDefaults.standard.set(installed, forKey: "wakesRemotely")
            if installed {
                self.wakesRemotely = true
            } else {
                try? FileManager.default.removeItem(at: Self.remoteFlag)
            }
        }
    }

    // Replaces the wake link, for when someone else got hold of it. The helper only knows its topics from a file root wrote, so this asks for the password.
    // After a cancelled password dialog the old link still works and is still the one shown. Once the helper's files changed, the old link is gone for good, even if the helper did not start.
    func resetWakeLink() {
        guard !isAsking, wakesRemotely else { return }
        wakeLinkNote = nil
        isAsking = true
        let topic = Self.newTopic()
        // Saved before root changes anything, so the next launch can finish a reset that SImulant did not live to see the end of.
        UserDefaults.standard.set(topic, forKey: "pendingWakeTopic")
        Task {
            let installed = await Task.detached {
                Self.installHelper(wake: topic, isReset: true, prompt: "SImulant needs your password to replace the wake link. The old link and the shortcut made from it stop working.")
            }.value
            if !installed, Self.helperKnows(Self.wakeTopic) {
                wakeLinkNote = "The link was not reset."
            } else {
                UserDefaults.standard.set(topic, forKey: "wakeTopic")
                wakeLink = Self.link(topic)
                if !installed { helperDidNotStart() }
            }
            UserDefaults.standard.removeObject(forKey: "pendingWakeTopic")
            isAsking = false
            updateLid()
        }
    }

    // Everything that needs the helper goes off, and turning it on again installs the helper again.
    private func helperDidNotStart() {
        setWakesRemotely(false)
        wakeLinkNote = "The old link is gone, but the helper did not start. Turn on Wake from iPhone to try again."
        if lidForAgents {
            saveLidForAgents(false)
            lidNote = "Lid mode could not start."
        }
    }

    // Makes the topics that are missing. Settings copied from another Mac, by a migration, a backup or a disk image, get new ones, or both Macs would share one wake link. True for such a copy.
    nonisolated private static func makeTopics(machine: String?) -> Bool {
        let defaults = UserDefaults.standard
        let madeOn = defaults.string(forKey: "topicsMadeOn")
        let isCopy = machine != nil && madeOn != nil && machine != madeOn
        if isCopy {
            for key in ["wakeTopic", "alertTopic", "pendingWakeTopic"] { defaults.removeObject(forKey: key) }
        }
        for key in ["wakeTopic", "alertTopic"] where topic(key) == nil {
            defaults.set(newTopic(), forKey: key)
        }
        // Topics from before this was saved stay and count as made on this Mac.
        if let machine, machine != madeOn { defaults.set(machine, forKey: "topicsMadeOn") }
        return isCopy
    }

    // A hash of the hardware UUID, which stays the same when macOS is installed again. nil when macOS does not tell.
    nonisolated private static func machineID() -> String? {
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        guard let id = IORegistryEntryCreateCFProperty(device, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String, !id.isEmpty else { return nil }
        return SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func link(_ topic: String) -> URL? {
        URL(string: "https://ntfy.sh/\(topic)/trigger")
    }

    // 122 random bits, so nobody can guess it.
    nonisolated private static func newTopic() -> String {
        "simulant-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    // The helper posts "Mac is awake" here after the wake link woke the Mac. The iPhone gets it by subscribing to this topic in the ntfy app.
    var alertTopic: String? {
        Self.topic("alertTopic")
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

    func allowSleepAgain() {
        guard !isAsking else { return }
        isAsking = true
        Task {
            _ = await Task.detached { Self.runAsAdmin("/usr/bin/pmset -a disablesleep 0", prompt: "SImulant needs your password to let the Mac sleep again.") }.value
            isAsking = false
            let disabled = Self.sleepIsDisabled()
            if sleepDisabled != disabled { sleepDisabled = disabled }
            sleepLeftOff = disabled
        }
    }

    // Brings what the panel shows up to date when it opens, instead of at the next tick.
    func refresh() {
        updateLid()
        if sleepLeftOff {
            let leftOff = !holding && sleepDisabled
            if sleepLeftOff != leftOff { sleepLeftOff = leftOff }
        }
        guard isPanelOpen else { return }
        Task {
            let names = await Task.detached { Self.otherAppsKeepingAwake() }.value
            if names != otherHolders { otherHolders = names }
        }
    }

    private func tick() {
        refresh()
        if fixesWifi, isAwake || holding, !wifiOK, !internetOK, let since = wifiLostSince,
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
    nonisolated private static let helperLabel = "local.simulant.lidguard"
    nonisolated private static let helperFolder = "/Library/Application Support/SImulant"
    nonisolated private static let helperScriptPath = helperFolder + "/lid-guard.sh"
    nonisolated private static let helperPlistPath = "/Library/LaunchDaemons/\(helperLabel).plist"
    nonisolated private static let wakeRequestPath = helperFolder + "/wake-request"
    // The wake topic is the only key to waking the Mac, so the helper reads it from a file only root can read, not from its arguments, which every user of the Mac can see.
    nonisolated private static let topicsPath = helperFolder + "/topics"

    nonisolated private static var wakeTopic: String? { topic("wakeTopic") }

    // nil unless it is a topic the helper accepts: letters, digits, - and _.
    nonisolated private static func topic(_ key: String) -> String? {
        guard let value = UserDefaults.standard.string(forKey: key), !value.isEmpty,
              value.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }) else { return nil }
        return value
    }

    nonisolated private static func topicsFile(wake: String?) -> Data {
        Data([wake, topic("alertTopic")].map { ($0 ?? "") + "\n" }.joined().utf8)
    }

    // The helper keeps the Mac awake for 10 minutes after it saw the wake link opened, the same test as its requested(), unless the battery is low. nil when it does not.
    nonisolated private static func wakeLinkEnd() -> Date? {
        guard let text = try? String(contentsOfFile: wakeRequestPath, encoding: .utf8),
              let first = text.split(separator: " ").first, let time = TimeInterval(first),
              Date().timeIntervalSince1970 - time < 600, !batteryIsLow() else { return nil }
        return Date(timeIntervalSince1970: time + 600)
    }

    // The apps holding a sleep assertion, named after the app a process belongs to. caffeinate and runningboardd hold theirs on behalf of another process, which names it instead.
    nonisolated private static func otherAppsKeepingAwake() -> [String] {
        var out: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&out) == kIOReturnSuccess, let byProcess = out?.takeRetainedValue() as NSDictionary? else { return [] }
        let me = Int(getpid())
        var names = Set<String>()
        for case let assertions as [[String: Any]] in byProcess.allValues {
            for assertion in assertions {
                let type = assertion["AssertionTrueType"] as? String ?? assertion["AssertType"] as? String
                guard type == "PreventUserIdleSystemSleep" || type == "PreventSystemSleep",
                      assertion["AssertLevel"] as? Int ?? 0 > 0,
                      let owner = assertion["AssertPID"] as? Int else { continue }
                let pid = assertion["AssertionOnBehalfOfPID"] as? Int ?? owner
                guard owner != me, pid != me else { continue }
                // macOS itself holds this while the display is on. It says nothing the person can act on.
                if assertion["AssertName"] as? String == "Powerd - Prevent sleep while display is on" { continue }
                if let name = appName(pid_t(pid)) ?? assertion["Process Name"] as? String, !name.isEmpty {
                    names.insert(name)
                }
            }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // The outermost app bundle the process runs from, so a helper inside an app gets the app's name, or else the program's name.
    nonisolated private static func appName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if let app = path.range(of: ".app/") {
            return (String(path[..<app.lowerBound]) as NSString).lastPathComponent
        }
        return (path as NSString).lastPathComponent
    }

    // Runs as root from launchd, also after a restart.
    // Lid mode: while the lid mode file exists (or a wake link was opened in the last 10 minutes), SImulant runs and the battery is above the limit, it turns sleep off. Otherwise it turns sleep back on if it was the one that turned it off. SImulant may be gone for 30 seconds, so an update does not stop lid mode.
    // Wake from iPhone: while the remote wake file exists, it keeps a wake scheduled 5 minutes ahead. After each wake it asks ntfy.sh for new messages on the topic and, if the link was opened, keeps the Mac awake and wakes it fully.
    // It never writes to the user's files, only checks whether they exist.
    // It looks at the files every second for as long as the Mac is on, so a round that finds nothing new starts no program at all: the shell reads the files itself,
    // takes the time from SECONDS, which counts on while the Mac sleeps, and waits in read on a pipe that never gets anything. It is written for bash, whose read has a time limit.
    // The topics come from a file only root can read and reach curl on its input, so no other user of the Mac sees them in ps. The last argument only marks which topics were installed.
    nonisolated private static let helperScript = """
    #!/bin/bash
    flag="$1"; uid="$2"; limit="$3"; remote="$4"
    dir="/Library/Application Support/SImulant"; request="$dir/wake-request"; logfile="$dir/helper.log"
    held=0; gone=0; low=0; sched=""; fresh=0; quiet=0; app=""
    start=$(/bin/date +%s); SECONDS=0; now=$start; last=$start
    /bin/rm -f "$dir/tick"; /usr/bin/mkfifo -m 600 "$dir/tick" && exec 3<>"$dir/tick"; /bin/rm -f "$dir/tick"
    # Without the pipe read would return at once, so sleep waits instead.
    if { : >&3; } 2>/dev/null; then pause() { read -r -t 1 -u 3; }; else pause() { /bin/sleep 1 & wait $!; }; fi
    topic=""; alert=""
    { read -r topic; read -r alert; } 2>/dev/null < "$dir/topics"
    case "$topic" in *[!A-Za-z0-9_-]*) topic="";; esac
    case "$alert" in *[!A-Za-z0-9_-]*) alert="";; esac
    disabled() { [[ "$(/usr/bin/pmset -g)" =~ SleepDisabled[[:space:]]+1 ]]; }
    # The battery is at the limit or below and nothing charges the Mac.
    lowbattery() {
        batt=$(/usr/bin/pmset -g batt)
        [[ "$batt" == *"Battery Power"* && "$batt" =~ ([0-9]+)% ]] && pct=${BASH_REMATCH[1]} && [ "$pct" -le "$limit" ]
    }
    # SImulant runs. Its process is looked up when it is gone, and once a minute in case another one got its number.
    running() {
        [ -n "$app" ] && [ $((n % 60)) != 0 ] && kill -0 "$app" 2>/dev/null && return 0
        app=$(/usr/bin/pgrep -o -u "$uid" -x SImulant)
        [ -n "$app" ]
    }
    log() {
        [ "$(/usr/bin/stat -f %z "$logfile" 2>/dev/null || echo 0)" -gt 200000 ] && /bin/mv -f "$logfile" "$logfile.old"
        echo "$(/bin/date '+%F %T') $*" >> "$logfile"
    }
    stamp() { /bin/date -r "$1" '+%m/%d/%y %H:%M:%S'; }
    unschedule() {
        [ -n "$sched" ] && [ "$sched" -gt "$now" ] && /usr/bin/pmset schedule cancel wake "$(stamp "$sched")" >/dev/null 2>&1
        sched=""
    }
    schedule() {
        if [ -z "$sched" ] || [ $((sched - now)) -lt 120 ]; then
            unschedule
            sched=$((now + 300))
            /usr/bin/pmset schedule wake "$(stamp "$sched")" >/dev/null 2>&1 || sched=""
        fi
    }
    poll() {
        since=""
        [ -e "$request" ] && read -r _ since _ < "$request"
        case "$since" in ""|*[!A-Za-z0-9]*) since=$((now - 600));; esac
        out=$(printf 'url = "https://ntfy.sh/%s/json?poll=1&since=%s"\\n' "$topic" "$since" | /usr/bin/curl -fsS --max-time 8 --max-filesize 4194304 -K - 2>/dev/null) || return 1
        id=$(printf '%s\\n' "$out" | /usr/bin/grep '"event":"message"' | /usr/bin/tail -1 | /usr/bin/grep -Eo '"id":"[A-Za-z0-9]{1,64}"' | /usr/bin/head -1 | /usr/bin/cut -d'"' -f4)
        [ -n "$id" ] || return 0
        echo "$(/bin/date +%s) $id" > "$request"
        log "wake link opened ($id)"
        /usr/bin/caffeinate -u -t 5 >/dev/null 2>&1 &
        alert
        return 0
    }
    # Tells the iPhone the Mac woke, on a second topic, since a message on the wake topic would read as another wake request.
    alert() {
        [ -n "$alert" ] || return 0
        msg="It stays awake for 10 minutes so an agent can start."
        lowbattery && msg="The battery is at $pct%, so it does not stay awake."
        printf 'url = "https://ntfy.sh/%s"\\n' "$alert" | /usr/bin/curl -fsS --max-time 15 -H "Title: Mac is awake" -H "Tags: computer" -d "$msg" -K - >/dev/null 2>&1 || log "wake alert not sent" &
    }
    requested() {
        t=""
        [ -e "$request" ] && read -r t _ < "$request"
        case "$t" in ""|*[!0-9]*) return 1;; esac
        [ $((now - t)) -lt 600 ]
    }
    disabled && held=1
    trap 'unschedule; [ "$held" = 1 ] && /usr/bin/pmset -a disablesleep 0; exit 0' INT TERM HUP
    n=0
    while :; do
        now=$((start + SECONDS))
        if [ $((now - last)) -gt 30 ] && [ -n "$topic" ] && [ -e "$remote" ]; then
            log "woke after $((now - last))s asleep"
            fresh=6
            /usr/bin/caffeinate -i -t 30 >/dev/null 2>&1 &
        fi
        last=$now
        # Wake from iPhone asks once a minute, and every second just after a wake, when the Mac may soon sleep again.
        if [ -n "$topic" ] && [ -e "$remote" ]; then
            if [ "$fresh" -gt 0 ] || [ $((n % 5)) = 0 ]; then
                schedule
                if [ "$fresh" -gt 0 ] || [ "$quiet" -ge 11 ]; then
                    quiet=0
                    if poll; then fresh=0; else [ "$fresh" -gt 0 ] && fresh=$((fresh - 1)); fi
                else
                    quiet=$((quiet + 1))
                fi
            fi
        elif [ -n "$sched" ]; then
            unschedule
        fi
        # Lid mode every second, so the lid can close soon after an agent starts. The battery is checked every 30 seconds and the sleep setting every 10, and both right away before sleep is turned off. A battery that was low is checked again every 5 seconds.
        want=0
        if [ -e "$flag" ] || requested; then
            if running; then gone=0; else gone=$((gone + 1)); fi
            [ "$gone" -lt 30 ] && want=1
            if [ "$held$low" = 00 ] || [ $((n % (low ? 5 : 30))) = 0 ]; then
                if lowbattery; then low=1; else low=0; fi
            fi
            [ "$low" = 1 ] && want=0
        else
            gone=0; low=0
        fi
        if [ "$want" = 1 ]; then
            if [ "$held" = 0 ] || [ $((n % 10)) = 0 ]; then disabled || /usr/bin/pmset -a disablesleep 1; fi
            held=1
        elif [ "$held" = 1 ]; then
            /usr/bin/pmset -a disablesleep 0
            held=0
        fi
        n=$(((n + 1) % 3600))
        pause
    done

    """

    nonisolated private static func helperPlist(wake: String?) -> Data {
        let plist: [String: Any] = [
            "Label": helperLabel,
            "ProgramArguments": ["/bin/bash", helperScriptPath, lidFlag.path, String(getuid()), String(lowBattery), remoteFlag.path, topicsStamp(wake: wake)],
            "RunAtLoad": true,
            "KeepAlive": true,
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }

    // SImulant cannot read the topics file, so the plist carries a hash of it: new topics make the plist differ, and the helper is installed again.
    nonisolated private static func topicsStamp(wake: String?) -> String {
        "topics-" + SHA256.hash(data: topicsFile(wake: wake)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func helperIsInstalled(wake: String? = wakeTopic) -> Bool {
        FileManager.default.contents(atPath: helperScriptPath) == Data(helperScript.utf8)
            && FileManager.default.contents(atPath: helperPlistPath) == helperPlist(wake: wake)
    }

    // Whether the installed helper was set up with this wake topic, going by the hash in its plist.
    nonisolated private static func helperKnows(_ wake: String?) -> Bool {
        guard let plist = FileManager.default.contents(atPath: helperPlistPath) else { return false }
        return plist.range(of: Data(topicsStamp(wake: wake).utf8)) != nil
    }

    // Everything goes through the one command that runs as root, so nothing passes through a folder another process could change while the password dialog is open.
    // The script and plist are inside the command. The topics are not, since every user of the Mac can see a running command in ps:
    // root copies them from a file in the person's own folder, reading it as the person, so a link there cannot point root at another file.
    nonisolated private static func installHelper(
        wake: String? = wakeTopic,
        isReset: Bool = false,
        prompt: String = "SImulant needs your password to install its helper, which keeps the Mac awake with the lid closed and wakes it from your iPhone, also after a restart."
    ) -> Bool {
        let staged = folder.appending(path: "topics")
        defer { try? FileManager.default.removeItem(at: staged) }
        try? FileManager.default.removeItem(at: staged)
        guard FileManager.default.createFile(atPath: staged.path, contents: topicsFile(wake: wake), attributes: [.posixPermissions: 0o600]) else { return false }
        let helper = shellQuote(helperFolder)
        // Every file is written next to its place first, in folders only root can change, and they are all moved at the end, so a step that fails leaves the old helper as it was.
        func write(_ write: String, _ path: String, mode: String) -> String {
            let new = shellQuote(path + ".new")
            return "/bin/rm -f \(new) && (umask 077; \(write) > \(new))"
                + " && /usr/sbin/chown root:wheel \(new) && /bin/chmod \(mode) \(new)"
        }
        func move(_ path: String) -> String { "/bin/mv -f \(shellQuote(path + ".new")) \(shellQuote(path))" }
        // Another program of the person could swap the topics while the password dialog is open, so root only takes the ones this was started with.
        let digest = SHA256.hash(data: topicsFile(wake: wake)).map { String(format: "%02x", $0) }.joined()
        // printf is built into sh, so the contents never show up in ps as the arguments of a program.
        func contents(_ data: Data) -> String { "printf %s \(data.base64EncodedString()) | /usr/bin/base64 -D" }
        let command = [
            "[ ! -L \(helper) ]",
            "/usr/bin/install -d -o root -g wheel -m 755 \(helper)",
            "/usr/sbin/chown root:wheel \(helper)",
            "/bin/chmod 755 \(helper)",
            "[ -f \(shellQuote(staged.path)) ]",
            write("/usr/bin/sudo -n -u '#\(getuid())' /usr/bin/head -c 1024 \(shellQuote(staged.path))", topicsPath, mode: "600"),
            "[ \"$(/sbin/sha256sum < \(shellQuote(topicsPath + ".new")) | /usr/bin/cut -c1-64)\" = \(digest) ]",
            write(contents(Data(helperScript.utf8)), helperScriptPath, mode: "644"),
            write(contents(helperPlist(wake: wake)), helperPlistPath, mode: "644"),
            // The plist goes first, since its hash is how SImulant tells which topics the helper has.
            move(helperPlistPath), move(topicsPath), move(helperScriptPath),
            // The old helper can take a moment to stop, and until then launchd refuses the new one.
            "{ /bin/launchctl bootout system/\(helperLabel) 2>/dev/null; /bin/sleep 1; i=0; while [ $i -lt 20 ] && /bin/launchctl print system/\(helperLabel) >/dev/null 2>&1; do /bin/sleep 1; i=$((i + 1)); done; true; }",
            // Whoever had the old link may have just used it. That wake ends with the link.
            isReset ? "/bin/rm -f \(shellQuote(wakeRequestPath))" : "true",
            // Without its plist a helper that did not start counts as not installed, instead of starting by itself after a restart.
            "{ /bin/launchctl bootstrap system \(shellQuote(helperPlistPath)) || { /bin/sleep 3; /bin/launchctl bootstrap system \(shellQuote(helperPlistPath)); } || { /bin/rm -f \(shellQuote(helperPlistPath)); false; }; }",
        ].joined(separator: " && ")
        return runAsAdmin(command, prompt: prompt) && helperIsInstalled(wake: wake)
    }

    // Lid guards from earlier versions of SImulant used one file each.
    nonisolated private static func removeOldGuardFiles() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix("lid-guard-") {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    // The script reaches osascript on its input, not as an argument, so the command and what it writes stay out of ps.
    nonisolated private static func runAsAdmin(_ command: String, prompt: String) -> Bool {
        let source = "do shell script \(appleScriptQuote(command)) with prompt \(appleScriptQuote(prompt)) with administrator privileges"
        return runStatus("/usr/bin/osascript", ["-"], input: Data(source.utf8)) == 0
    }

    // nil when there is no lid mode file. One read, so the helper removing it in between cannot make it look empty.
    nonisolated private static func lidFlagText() -> String? {
        (try? Data(contentsOf: lidFlag)).map { String(decoding: $0, as: UTF8.self) }
    }

    // The lid is closed and that would put the Mac to sleep. With an external display on power, a closed lid does not, so the Mac is in use.
    nonisolated private static func closedLidSleeps() -> Bool {
        lidIsClosed() && rootDomainFlag("AppleClamshellCausesSleep")
    }

    // False on a Mac without a lid.
    nonisolated static func lidIsClosed() -> Bool {
        rootDomainFlag("AppleClamshellState")
    }

    // What pmset -g shows as SleepDisabled, read without starting pmset.
    nonisolated static func sleepIsDisabled() -> Bool {
        rootDomainFlag("SleepDisabled")
    }

    nonisolated private static func rootDomainFlag(_ key: String) -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
    }

    // The same test the helper makes with pmset -g batt, so agent lid mode does not start only for the helper to stop it.
    nonisolated private static func batteryIsLow() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue,
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            return Int((Double(current) * 100 / Double(maximum)).rounded()) <= lowBattery
        }
        return false
    }

    nonisolated private static func restartWifi() async {
        let ports = run("/usr/sbin/networksetup", ["-listallhardwareports"]).components(separatedBy: "\n")
        guard let index = ports.firstIndex(where: { $0.hasSuffix(": Wi-Fi") }), index + 1 < ports.count,
              ports[index + 1].hasPrefix("Device: ") else { return }
        let device = String(ports[index + 1].dropFirst("Device: ".count)).trimmingCharacters(in: .whitespaces)
        guard !device.isEmpty, run("/usr/sbin/networksetup", ["-getairportpower", device]).contains(": On") else { return }
        wifiTurnedOff.withLock { $0 = device }
        run("/usr/sbin/networksetup", ["-setairportpower", device, "off"])
        try? await Task.sleep(for: .seconds(3))
        run("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
        wifiTurnedOff.withLock { $0 = nil }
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

func runStatus(_ path: String, _ arguments: [String], input: Data? = nil) -> Int32 {
    runProcess(path, arguments, input: input).status
}

private func runProcess(_ path: String, _ arguments: [String], input: Data? = nil) -> (output: String, status: Int32) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let inputPipe = input.map { _ in Pipe() }
    if let inputPipe { process.standardInput = inputPipe }
    do { try process.run() } catch { return ("", -1) }
    if let input, let inputPipe {
        try? inputPipe.fileHandleForWriting.write(contentsOf: input)
        try? inputPipe.fileHandleForWriting.close()
    }
    let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
    process.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
}
