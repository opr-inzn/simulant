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
    private(set) var isPaused = false
    private(set) var pausedCount = 0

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

    var heatLabel: String {
        if isPaused { return "Hot, agents paused" }
        switch thermal {
        case .nominal: return "Cool"
        case .fair: return "Warm"
        case .serious: return "Hot"
        default: return "Very hot"
        }
    }

    private var stopped: [StoppedProc] = []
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
        let (procs, found) = await Task.detached { (Procs.all(), ThreadScanner.scan()) }.value
        threads = found
        thermal = ProcessInfo.processInfo.thermalState
        batteryC = Self.batteryTemperature()
        updateApps(procs)
        checkHeat(procs)
    }

    // MARK: Heat

    private func checkHeat(_ procs: [ProcInfo]) {
        let battery = batteryC ?? 0
        let tooHot = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue || battery >= Double(batteryLimit)
        if pausesWhenHot, tooHot {
            coolSince = nil
            if !isPaused {
                isPaused = true
                notify("Agents paused", "The Mac is too hot. Agents start again when it is cool.")
            }
            pause(HeatTargets.find(in: procs))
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

    private func pause(_ targets: [ProcInfo]) {
        for proc in targets where !stopped.contains(where: { $0.pid == proc.pid && $0.start == proc.start }) {
            if kill(proc.pid, SIGSTOP) == 0 {
                stopped.append(StoppedProc(pid: proc.pid, start: proc.start))
            }
        }
        pausedCount = stopped.count
        saveStopped()
    }

    private func resume(reason: String?) {
        let current = Dictionary(Procs.all().map { ($0.pid, $0.start) }, uniquingKeysWith: { first, _ in first })
        for proc in stopped where current[proc.pid] == proc.start {
            kill(proc.pid, SIGCONT)
        }
        stopped = []
        pausedCount = 0
        isPaused = false
        coolSince = nil
        saveStopped()
        if let reason { notify("Agents running again", reason) }
    }

    private func saveStopped() {
        if stopped.isEmpty {
            try? FileManager.default.removeItem(at: stoppedURL)
        } else if let data = try? JSONEncoder().encode(stopped) {
            try? data.write(to: stoppedURL, options: .atomic)
        }
    }

    private static func batteryTemperature() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "Temperature" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int else { return nil }
        return Double(value) / 100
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
    static let heavy: Set<String> = ["swift-build", "swift-frontend", "swiftc", "swift-driver", "xcodebuild", "clang", "ld", "cargo", "rustc", "tart", "com.apple.Virtualization.VirtualMachine"]
    static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "tmux", "screen", "login"]

    static func find(in procs: [ProcInfo]) -> [ProcInfo] {
        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: procs, by: \.ppid)
        let me = getpid()
        var picked: [pid_t: ProcInfo] = [:]
        for root in procs where agents.contains(root.name) || heavy.contains(root.name) {
            // A shell that sees its foreground job stop puts it in the background, and after SIGCONT the job then stops itself on the first terminal read.
            let isTerminalJob = root.hasTerminal && byPID[root.ppid].map { shells.contains($0.name.trimmingCharacters(in: ["-"])) } == true
            if !isTerminalJob { picked[root.pid] = root }
            var queue = children[root.pid] ?? []
            while let next = queue.popLast() {
                guard picked[next.pid] == nil else { continue }
                picked[next.pid] = next
                queue += children[next.pid] ?? []
            }
        }
        picked[me] = nil
        return picked.values.filter { $0.pid > 1 }
    }
}
