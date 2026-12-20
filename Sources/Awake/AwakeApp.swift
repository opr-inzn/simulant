import CoreImage.CIFilterBuiltins
import ServiceManagement
import SwiftUI

@main
@MainActor
enum AwakeApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: StatusController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let monitor = Monitor()
        let keeper = Keeper(agentsWork: { monitor.agentsWork })
        status = StatusController(keeper: keeper, monitor: monitor)
    }
}

struct Panel: View {
    let keeper: Keeper
    let monitor: Monitor
    var isShown = true
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    // Sections fold again whenever the panel closes, so it always opens short.
    @State private var showsDone = false
    @State private var showsSettings = false
    @State private var showsWakeLink = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(alignment: .leading, spacing: 0) {
                    header("Active", monitor.active.count)
                    if monitor.active.isEmpty {
                        Text("No agent is working.")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(monitor.active) { thread in
                                ActiveRow(thread: thread, now: context.date, isPaused: monitor.isPaused)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: monitor.active.count > 5 ? 380 : nil)
                    .fixedSize(horizontal: false, vertical: monitor.active.count <= 5)
                    }

                    Divider().padding(.vertical, 8)
                    header("Sleep", nil)
                    SleepReasons(keeper: keeper, monitor: monitor, now: context.date)
                }
            }

            if !monitor.done.isEmpty {
                Divider().padding(.vertical, 8)
                foldingHeader("Done", isOpen: $showsDone)
                if showsDone {
                VStack(alignment: .leading, spacing: 12) {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(monitor.done) { thread in
                                DoneRow(thread: thread, now: context.date)
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
                }
            }

            Divider().padding(.vertical, 8)
            foldingHeader("Settings", isOpen: $showsSettings)
            if showsSettings {
                controls
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(width: 340)
        // Keeps the content at the top while the window catches up with a new height. Centered, it jumped when a section folded.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .environment(\.panelIsShown, isShown)
        .onChange(of: isShown) { _, shown in
            guard !shown else { return }
            showsDone = false
            showsSettings = false
            showsWakeLink = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .awakePanelWillOpen)) { _ in
            opensAtLogin = SMAppService.mainApp.status == .enabled
            keeper.refresh()
        }
    }

    private func header(_ title: String, _ count: Int?) -> some View {
        Text(count.map { "\(title) (\($0))" } ?? title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.bottom, 8)
    }

    private func foldingHeader(_ title: String, isOpen: Binding<Bool>) -> some View {
        Button {
            isOpen.wrappedValue.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                Spacer()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(NoPressButtonStyle())
        .padding(.bottom, isOpen.wrappedValue ? 8 : 0)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            SwitchRow("Stay awake", isOn: Binding(get: { keeper.isAwake }, set: { keeper.setAwake($0) }))
            SwitchRow("Lid closed while agents work", isOn: Binding(get: { keeper.lidForAgents }, set: { keeper.setLidForAgents($0) }))
                .disabled(keeper.isAsking)
                .help("With the lid closed, the Mac stays awake while an agent works and sleeps 2 minutes after the last one finishes. Off, it sleeps when the lid closes. It also sleeps at \(Keeper.lowBattery)% battery.")
            if let lidNote = keeper.lidNote {
                note(lidNote)
            }
            HStack(spacing: 6) {
                Text("Wake from iPhone")
                if keeper.wakesRemotely {
                    Button { showsWakeLink.toggle() } label: {
                        Image(systemName: "qrcode")
                            .foregroundStyle(showsWakeLink ? .primary : .secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(showsWakeLink ? "Hide the wake link" : "Show the wake link")
                }
                Spacer()
                Toggle("", isOn: Binding(get: { keeper.wakesRemotely }, set: { keeper.setWakesRemotely($0) }))
                    .labelsHidden()
                    .disabled(keeper.isAsking)
            }
            if keeper.wakesRemotely, showsWakeLink, let link = keeper.wakeLink {
                WakeLink(link: link)
            }
            SwitchRow("Reconnect Wi-Fi when it drops", isOn: Binding(get: { keeper.fixesWifi }, set: { keeper.fixesWifi = $0 }))
            SwitchRow("Pause agents when hot", isOn: Binding(get: { monitor.pausesWhenHot }, set: { monitor.pausesWhenHot = $0 }))
            if monitor.pausesWhenHot {
                HStack(spacing: 4) {
                    Text("Battery limit")
                    Spacer()
                    // A plain value that opens the list, instead of a boxed pop-up button.
                    Menu {
                        // In a menu, a toggle shows as an item with a checkmark.
                        ForEach(Set([35, 38, 40, 42, 45, monitor.batteryLimit]).sorted(), id: \.self) { limit in
                            Toggle("\(limit) °C", isOn: Binding(get: { monitor.batteryLimit == limit }, set: { _ in monitor.batteryLimit = limit }))
                        }
                        // The settings use switches and a custom button style. Menu items need the standard ones to show as normal menu items.
                        .toggleStyle(.automatic)
                        .buttonStyle(.automatic)
                    } label: {
                        HStack(spacing: 3) {
                            Text("\(monitor.batteryLimit) °C")
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(NoPressButtonStyle())
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                .help("Agents pause when macOS says the Mac is hot, or when the battery reaches this heat.")
            }
            if monitor.isPaused {
                note("\(monitor.pausedCount) programs are paused. They start again after 2 minutes of cool.")
            }
            SwitchRow("Open at login", isOn: Binding(get: { opensAtLogin }, set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                } catch {}
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }))

            HStack {
                Button { Lock.now() } label: {
                    Label("Lock Mac", systemImage: "lock")
                }
                Spacer()
                Button("Quit Awake") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .controlSize(.regular)
            .padding(.top, 8)
        }
        .font(.system(size: 12))
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }
}

// What keeps the Mac from sleeping right now. Awake's own reasons come first, then other apps.
struct SleepReasons: View {
    let keeper: Keeper
    let monitor: Monitor
    let now: Date

    private struct Reason {
        let symbol: String
        let text: String
        var help = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(reasons.enumerated()), id: \.offset) { _, reason in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: reason.symbol)
                        .frame(width: 14)
                    Text(reason.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .help(reason.help)
            }
            if keeper.sleepLeftOff {
                Button("Let the Mac sleep again") { keeper.allowSleepAgain() }
                    .disabled(keeper.isAsking)
                    .controlSize(.small)
                    .padding(.top, 2)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private var reasons: [Reason] {
        var list: [Reason] = []
        // Sleep off: the Mac stays awake even with the lid closed.
        if keeper.flagMade {
            let agents = monitor.keepingAwake
            let working = agents.filter { $0.state == .working }.count
            let waiting = agents.count - working
            if monitor.isPaused {
                list.append(Reason(symbol: "thermometer.medium", text: "Off while agents are paused for heat", help: "They start again after 2 minutes of cool."))
            } else if !agents.isEmpty {
                let parts = [working > 0 ? "\(working) \(working == 1 ? "agent works" : "agents work")" : nil,
                             waiting > 0 ? "\(waiting) \(waiting == 1 ? "waits" : "wait")" : nil].compactMap { $0 }
                let text = working == 0 ? "Off while \(waiting) \(waiting == 1 ? "agent waits" : "agents wait")" : "Off while " + parts.joined(separator: " and ")
                list.append(Reason(symbol: "sparkles", text: text, help: "Lid closed while agents work is on, so the Mac does not sleep, even with the lid closed. A quiet Claude Code session counts for up to 30 minutes, since a long build looks the same. A T3 Code thread waiting on a background command counts too."))
            } else {
                let left = Int(keeper.lastWork.addingTimeInterval(Keeper.agentGrace).timeIntervalSince(now).rounded(.up))
                let text = left > 0 ? "Off for \(left / 60):" + String(format: "%02d", left % 60) + " more, the last agent finished" : "On again in a moment, the last agent finished"
                list.append(Reason(symbol: "hourglass", text: text, help: "Agents pause between steps, so sleep stays off for 2 minutes after the last one stops."))
            }
        }
        if let ends = keeper.wakeLinkEnds, ends > now {
            let minutes = Int(ends.timeIntervalSince(now) / 60) + 1
            list.append(Reason(symbol: "iphone", text: "Off for \(minutes) more min, woken from iPhone", help: "The wake link keeps the Mac awake for 10 minutes so an agent can start."))
        }
        if keeper.sleepLeftOff {
            list.append(Reason(symbol: "exclamationmark.triangle", text: "Off since the last time Awake ran", help: "Awake quit while sleep was off and did not turn it back on."))
        } else if !keeper.holding, Keeper.sleepIsDisabled() {
            list.append(Reason(symbol: "exclamationmark.triangle", text: "Off, but not by Awake", help: "Something ran pmset -a disablesleep 1. pmset -a disablesleep 0 turns sleep back on."))
        }
        // Idle sleep off: closing the lid still puts the Mac to sleep.
        if keeper.isAwake {
            list.append(Reason(symbol: "cup.and.saucer", text: "Stay awake is on", help: "The Mac does not sleep when idle. Closing the lid still puts it to sleep."))
        }
        let others = keeper.otherHolders
        if !others.isEmpty {
            let names = ListFormatter.localizedString(byJoining: others)
            let verb = others.count == 1 ? "keeps" : "keep"
            list.append(Reason(symbol: "app.badge", text: list.isEmpty ? "\(names) \(verb) it awake" : "\(names) also \(verb) it awake", help: "These apps ask macOS to skip idle sleep. Closing the lid still puts the Mac to sleep."))
        }
        if list.isEmpty {
            list.append(Reason(symbol: "moon.zzz", text: "On. Nothing keeps the Mac awake."))
        }
        return list
    }
}

// Opening the link on the iPhone sends a message through ntfy.sh. The sleeping Mac checks for it every 5 minutes.
struct WakeLink: View {
    let link: URL

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let code = qrCode(link.absoluteString) {
                Image(nsImage: code)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 76, height: 76)
                    .padding(4)
                    .background(.white, in: RoundedRectangle(cornerRadius: 5))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Scan or open on your iPhone. Checked every 5 minutes while asleep.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Copy Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link.absoluteString, forType: .string)
                }
            }
        }
    }

    private func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

// A button that does not dim while it is pressed, for the section headers.
struct NoPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct SwitchRow: View {
    let title: String
    let isOn: Binding<Bool>

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        self.isOn = isOn
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
        }
    }
}

struct ActiveRow: View {
    let thread: AgentThread
    let now: Date
    let isPaused: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            TaskIcon(seed: thread.iconSeed, color: thread.color, motion: isPaused ? .none : thread.state == .working ? .spark : .pulse)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(thread.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .help(thread.title)
                    Spacer(minLength: 0)
                    Text(elapsed(Int(now.timeIntervalSince(thread.since))))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text([status, thread.projectName, thread.providerName].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { open(thread.source) }
    }

    private var status: String {
        if thread.state == .waiting { return "Waiting" }
        return isPaused ? "Paused for heat" : ""
    }
}

struct DoneRow: View {
    let thread: AgentThread
    let now: Date

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            TaskIcon(seed: thread.iconSeed, color: thread.color)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(thread.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .help(thread.title)
                    Spacer(minLength: 0)
                    Text(ago(Int(now.timeIntervalSince(thread.since))))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text([thread.state == .stopped ? "Stopped" : "", thread.projectName, thread.providerName].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { open(thread.source) }
    }
}

@MainActor private func open(_ source: Source) {
    guard let id = source.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
}

extension AgentThread {
    var iconSeed: String { project.isEmpty ? source.rawValue : project }
    // A T3 Code thread names the provider it runs on; a thread in Codex or Claude Code is its own provider.
    var providerName: String { provider.isEmpty ? source.rawValue : provider }
}

extension AgentThread {
    // The color follows the provider's family, so every Claude provider is orange whatever T3 Code calls it. The motion shows the state.
    var color: Color {
        let family = switch source {
        case .codex: "codex"
        case .claudeCode: "claudeAgent"
        case .t3: driver.lowercased()
        }
        if family.hasPrefix("claude") { return Color(red: 0.98, green: 0.62, blue: 0.26) }
        if family.hasPrefix("codex") { return Color(red: 0.70, green: 0.52, blue: 0.98) }
        if family.hasPrefix("antigravity") { return Color(red: 0.40, green: 0.82, blue: 0.48) }
        if family.hasPrefix("muse") { return Color(red: 0.42, green: 0.60, blue: 0.98) }
        if family.contains("mistral") { return Color(red: 0.96, green: 0.78, blue: 0.28) }
        let others = [Color(red: 0.96, green: 0.45, blue: 0.66), Color(red: 0.30, green: 0.80, blue: 0.86), Color(red: 0.72, green: 0.84, blue: 0.36)]
        var random = SeededRandom(seed: family)
        return others[random.next(others.count)]
    }
}

private func ago(_ seconds: Int) -> String {
    let s = max(seconds, 0)
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m ago" }
    return "\(s / 3600)h ago"
}

private func elapsed(_ seconds: Int) -> String {
    let s = max(seconds, 0)
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m " + String(format: "%02ds", s % 60) }
    return "\(s / 3600)h " + String(format: "%02dm", s % 3600 / 60)
}
