import AppKit
import IOKit
import Observation
import UserNotifications

@MainActor @Observable
final class Monitor {
    private(set) var threads: [AgentThread] = []
    private(set) var active: [AgentThread] = []
    private(set) var done: [AgentThread] = []
    private(set) var keepingAwake: [AgentThread] = []
    private(set) var thermal = ProcessInfo.processInfo.thermalState
    private(set) var batteryC: Double?
    private(set) var stopped: [StoppedProc] = []

    var isPaused: Bool { !stopped.isEmpty }
    var pausedCount: Int { stopped.count }

    var pausesWhenHot = UserDefaults.standard.object(forKey: "pausesWhenHot") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(pausesWhenHot, forKey: "pausesWhenHot")
            if pausesWhenHot { askForNotifications() } else if isPaused { resume(reason: nil) }
        }
    }
    var batteryLimit = UserDefaults.standard.object(forKey: "batteryLimit") as? Int ?? 40 {
        didSet { UserDefaults.standard.set(batteryLimit, forKey: "batteryLimit") }
    }

    // Agents paused for heat continue once the Mac is cool, so they count as well.
    var agentsWork: Bool { isPaused || !keepingAwake.isEmpty }

    private var coolSince: Date?
    private let watcher = PauseWatcher()
    private let stoppedURL: URL = {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/SImulant")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "paused.json")
    }()

    init() {
        stopped = StoppedProc.load(stoppedURL)
        resume(reason: nil)
        if pausesWhenHot { askForNotifications() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resume(reason: nil) }
        }
        Task { [weak self] in
            while true {
                await self?.tick()
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
            }
        }
    }

    private func tick() async {
        let previous = threads
        let scanned = await Task.detached { ThreadScanner.scan(previous: previous) }.value
        if scanned != threads {
            threads = scanned
            let nextActive = scanned.filter(\.state.isActive).sorted { $0.since < $1.since }
            let nextDone = Array(scanned.filter { !$0.state.isActive }.sorted { $0.since > $1.since }.prefix(6))
            // The threads that keep the Mac awake in agent lid mode. A Claude Code session counts as waiting when its transcript is quiet for 30 seconds, which a long build or test run also does, so it counts here. It stops counting after 30 quiet minutes.
            // A T3 Code thread waiting on a background command or a subagent has that work still running, so it counts too.
            let nextKeeping = scanned.filter { $0.state == .working || ($0.state == .waiting && ($0.source == .claudeCode || $0.pending == .tool)) }
            if nextActive != active { active = nextActive }
            if nextDone != done { done = nextDone }
            if nextKeeping != keepingAwake { keepingAwake = nextKeeping }
        }
        let nextThermal = ProcessInfo.processInfo.thermalState
        if nextThermal != thermal { thermal = nextThermal }
        let nextBattery = Self.batteryTemperature()
        if nextBattery != batteryC { batteryC = nextBattery }
        checkHeat()
    }

    // MARK: Heat

    // Only with the lid closed, as in a bag. With the lid open the Mac cools itself and its user can see to it, so agents keep working.
    private func checkHeat() {
        guard Keeper.lidIsClosed() else {
            if isPaused { resume(reason: nil) }
            return
        }
        let battery = batteryC ?? 0
        let tooHot = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue || battery >= Double(batteryLimit)
        if pausesWhenHot, tooHot {
            coolSince = nil
            let wasPaused = isPaused
            let procs = Procs.all()
            let alive = Dictionary(procs.map { ($0.pid, $0.start) }, uniquingKeysWith: { first, _ in first })
            stopped.removeAll { alive[$0.pid] != $0.start }
            pause(HeatTargets.find(in: procs))
            if !wasPaused, isPaused {
                notify("Agents paused", "The Mac is too hot. Agents start again when it is cool.")
            }
        } else if isPaused {
            let cool = thermal.rawValue <= ProcessInfo.ThermalState.fair.rawValue && battery <= Double(batteryLimit - 4)
            guard cool else { coolSince = nil; return }
            let since = coolSince ?? Date()
            coolSince = since
            if Date().timeIntervalSince(since) >= 120 {
                resume(reason: "The Mac is cool again. The agents work again.")
            }
        }
    }

    // Each process is saved to disk before it is stopped, so a later launch can always continue it.
    private func pause(_ targets: [ProcInfo]) {
        for proc in targets where !stopped.contains(where: { $0.pid == proc.pid && $0.start == proc.start }) {
            stopped.append(StoppedProc(pid: proc.pid, start: proc.start))
            guard saveStopped() else {
                stopped.removeLast()
                return
            }
            watcher.start(stoppedURL)
            if kill(proc.pid, SIGSTOP) != 0 {
                stopped.removeLast()
            }
        }
        saveStopped()
    }

    private func resume(reason: String?) {
        StoppedProc.continueAll(stopped)
        stopped = []
        coolSince = nil
        saveStopped()
        watcher.stop()
        if let reason { notify("Agents running again", reason) }
    }

    @discardableResult
    private func saveStopped() -> Bool {
        if stopped.isEmpty {
            try? FileManager.default.removeItem(at: stoppedURL)
            return true
        }
        guard let data = try? JSONEncoder().encode(stopped) else { return false }
        return (try? data.write(to: stoppedURL, options: .atomic)) != nil
    }

    private static func batteryTemperature() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func value(_ key: String) -> Int? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
        }
        // VirtualTemperature is in hundredths of a degree Celsius, but Temperature is in tenths of a kelvin.
        if let celsius = value("VirtualTemperature") { return Double(celsius) / 100 }
        if let kelvin = value("Temperature") { return Double(kelvin) / 10 - 273.15 }
        return nil
    }

    private func askForNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

struct StoppedProc: Codable, Sendable {
    let pid: pid_t
    let start: UInt64

    static func load(_ url: URL) -> [StoppedProc] {
        (try? JSONDecoder().decode([StoppedProc].self, from: Data(contentsOf: url))) ?? []
    }

    // Skips a process that ended and whose number another one has now.
    static func continueAll(_ list: [StoppedProc]) {
        guard !list.isEmpty else { return }
        let current = Dictionary(Procs.all().map { ($0.pid, $0.start) }, uniquingKeysWith: { first, _ in first })
        for proc in list where current[proc.pid] == proc.start {
            kill(proc.pid, SIGCONT)
        }
    }
}

enum HeatTargets {
    // agy is the Antigravity CLI, and cursor-agent is the Grok Build CLI. Muse Code runs as muse-bin-<version>.
    static let agents: Set<String> = ["claude", "codex", "agy", "cursor-agent"]
    // Other apps can have a program called vibe, so Mistral Vibe's only count when they are installed as Mistral Vibe.
    static let vibe: Set<String> = ["vibe", "vibe-acp", "vibe-rs"]
    static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "tmux", "screen", "login"]

    static func isAgent(_ proc: ProcInfo) -> Bool {
        agents.contains(proc.name) || agents.contains(proc.comm) || proc.path.contains("/claude/versions/") || proc.name.hasPrefix("muse-bin-")
            || (vibe.contains(proc.name) && proc.path.lowercased().contains("mistral"))
    }

    // Grok Build runs its agents in a background daemon, and Grok Bot runs its cloud agents' commands on the Mac through one.
    // Each daemon writes its process id to a file.
    private static func grokHosts(_ byPID: [pid_t: ProcInfo]) -> [ProcInfo] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var pids: [pid_t] = []
        if let text = try? String(contentsOf: home.appending(path: ".grok/agent-host-daemon/molten-daemon.pid"), encoding: .utf8),
           let pid = text.split(whereSeparator: \.isWhitespace).first.flatMap({ pid_t($0) }) {
            pids.append(pid)
        }
        if let data = try? Data(contentsOf: home.appending(path: ".grokbot/local-exec-supervisor.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let pid = (object["pid"] as? NSNumber)?.int32Value {
            pids.append(pid)
        }
        // A file left behind by a daemon that quit may name a process that has nothing to do with Grok.
        return pids.compactMap { byPID[$0] }.filter { $0.path.contains("/Grok") && $0.path.contains(".app/") }
    }

    static func find(in procs: [ProcInfo]) -> [ProcInfo] {
        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: procs, by: \.ppid)
        var picked: [pid_t: ProcInfo] = [:]
        var runsTart = false
        // The Grok daemons keep the apps connected, so they keep running. The commands and tools they started are paused, while the parts of the app they start are not.
        for host in grokHosts(byPID) {
            let bundle = host.path.components(separatedBy: ".app/").first.map { $0 + ".app/" } ?? host.path
            var queue = children[host.pid] ?? []
            var seen: Set<pid_t> = [host.pid]
            while let next = queue.popLast() {
                guard seen.insert(next.pid).inserted else { continue }
                queue += children[next.pid] ?? []
                if next.name == "tart" { runsTart = true }
                // A process whose path cannot be read may be part of the app, so it is left running.
                if !next.path.isEmpty, !next.path.hasPrefix(bundle) { picked[next.pid] = next }
            }
        }
        for root in procs where isAgent(root) {
            // A shell that sees its foreground job stop puts it in the background, and after SIGCONT the job then stops itself on the first terminal read.
            // The agent can be started by a launcher in the same job, so the job's first process is the one whose parent is a shell.
            var leader = root
            while let parent = byPID[leader.ppid], parent.pgid == root.pgid, parent.pid != leader.pid { leader = parent }
            let isTerminalJob = root.hasTerminal && byPID[leader.ppid].map { shells.contains($0.name.trimmingCharacters(in: ["-"])) } == true
            if !isTerminalJob { picked[root.pid] = root }
            var queue = children[root.pid] ?? []
            while let next = queue.popLast() {
                guard picked[next.pid] == nil else { continue }
                queue += children[next.pid] ?? []
                if isTerminalJob, next.pgid == root.pgid { continue }
                if next.name == "tart" { runsTart = true }
                picked[next.pid] = next
            }
        }
        // A tart VM runs in a Virtualization service that launchd starts, not in a child of tart.
        if runsTart {
            for proc in procs where proc.name == "com.apple.Virtualization.VirtualMachine" {
                picked[proc.pid] = proc
            }
        }
        picked[getpid()] = nil
        return picked.values.filter { $0.pid > 1 && !$0.isStopped && !$0.isTraced }
    }
}
