import AppKit
import IOKit
import Observation
import UserNotifications

struct ChatApp: Identifiable, Sendable {
    let name: String
    let bundlePath: String
    var isOpen = false
    var isBusy = false

    var id: String { name }
}

@MainActor @Observable
final class Monitor {
    private(set) var threads: [AgentThread] = []
    private(set) var apps: [ChatApp] = []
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

    var active: [AgentThread] { threads.filter(\.state.isActive).sorted { $0.since < $1.since } }
    var done: [AgentThread] { Array(threads.filter { !$0.state.isActive }.sorted { $0.since > $1.since }.prefix(6)) }

    private var coolSince: Date?
    private var lastCPU: [pid_t: UInt64] = [:]
    private var lastTick = Date()
    private let stoppedURL: URL = {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Awake")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "paused.json")
    }()

    private static let chatApps: [(name: String, bundleIDs: [String])] = [
        ("Claude", ["com.anthropic.claudefordesktop"]),
        ("ChatGPT", ["com.openai.codex", "com.openai.chat"]),
        ("Grok", ["com.anysphere.sand", "ai.x.grok"]),
        ("Muse", []),
    ]

    init() {
        apps = Self.installedChatApps()
        if let data = try? Data(contentsOf: stoppedURL), let leftovers = try? JSONDecoder().decode([StoppedProc].self, from: data) {
            stopped = leftovers
            resume(reason: nil)
        } else {
            try? FileManager.default.removeItem(at: stoppedURL)
        }
        if pausesWhenHot { askForNotifications() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resume(reason: nil) }
        }
        Task { [weak self] in
            while true {
                await self?.tick()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func tick() async {
        let previous = threads
        let (found, procs) = await Task.detached { (ThreadScanner.scan(previous: previous), Procs.all()) }.value
        threads = found
        thermal = ProcessInfo.processInfo.thermalState
        batteryC = Self.batteryTemperature()
        updateApps(procs)
        checkHeat()
    }

    // MARK: Heat

    private func checkHeat() {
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
            if kill(proc.pid, SIGSTOP) != 0 {
                stopped.removeLast()
            }
        }
        saveStopped()
    }

    private func resume(reason: String?) {
        let current = Dictionary(Procs.all().map { ($0.pid, $0.start) }, uniquingKeysWith: { first, _ in first })
        for proc in stopped where current[proc.pid] == proc.start {
            kill(proc.pid, SIGCONT)
        }
        stopped = []
        coolSince = nil
        saveStopped()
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

    // MARK: Apps

    private static func installedChatApps() -> [ChatApp] {
        chatApps.compactMap { entry in
            let url = entry.bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
                ?? ["/Applications", NSHomeDirectory() + "/Applications"].lazy.map { URL(fileURLWithPath: $0).appending(path: entry.name + ".app") }.first { FileManager.default.fileExists(atPath: $0.path) }
            return url.map { ChatApp(name: entry.name, bundlePath: $0.path) }
        }
    }

    private func updateApps(_ procs: [ProcInfo]) {
        let seconds = max(Date().timeIntervalSince(lastTick), 1)
        lastTick = Date()
        var cpu: [pid_t: UInt64] = [:]
        for index in apps.indices {
            let prefix = apps[index].bundlePath + "/"
            let mine = procs.filter { $0.path.hasPrefix(prefix) }
            var used: UInt64 = 0
            for proc in mine {
                cpu[proc.pid] = proc.cpuNanos
                if let before = lastCPU[proc.pid], proc.cpuNanos > before { used += proc.cpuNanos - before }
            }
            apps[index].isOpen = !mine.isEmpty
            apps[index].isBusy = Double(used) / 1e9 / seconds > 0.15
        }
        lastCPU = cpu
    }
}

struct StoppedProc: Codable, Sendable {
    let pid: pid_t
    let start: UInt64
}

enum HeatTargets {
    static let agents: Set<String> = ["claude", "codex"]
    static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "tmux", "screen", "login"]

    static func isAgent(_ proc: ProcInfo) -> Bool {
        agents.contains(proc.name) || agents.contains(proc.comm) || proc.path.contains("/claude/versions/")
    }

    static func find(in procs: [ProcInfo]) -> [ProcInfo] {
        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: procs, by: \.ppid)
        var picked: [pid_t: ProcInfo] = [:]
        var runsTart = false
        for root in procs where isAgent(root) {
            // A shell that sees its foreground job stop puts it in the background, and after SIGCONT the job then stops itself on the first terminal read.
            let isTerminalJob = root.hasTerminal && byPID[root.ppid].map { shells.contains($0.name.trimmingCharacters(in: ["-"])) } == true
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
