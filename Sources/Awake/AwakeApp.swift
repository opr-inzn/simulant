import ServiceManagement
import SwiftUI

@main
struct AwakeApp: App {
    @State private var keeper = Keeper()
    @State private var monitor = Monitor()

    var body: some Scene {
        MenuBarExtra {
            Panel(keeper: keeper, monitor: monitor)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: monitor.isPaused ? "thermometer.high" : keeper.isAwake ? "point.3.filled.connected.trianglepath.dotted" : "point.3.connected.trianglepath.dotted")
                if !monitor.active.isEmpty {
                    Text("\(monitor.active.count)")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct Panel: View {
    let keeper: Keeper
    let monitor: Monitor
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusRow
                .padding(.bottom, 14)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(alignment: .leading, spacing: 0) {
                    header("Active", monitor.active.count)
                    if monitor.active.isEmpty {
                        Text("No agent is working.")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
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
            }

            if !monitor.done.isEmpty {
                Divider().padding(.vertical, 14)
                header("Done", monitor.done.count)
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(monitor.done) { thread in
                        DoneRow(thread: thread)
                    }
                }
                .padding(.vertical, 6)
            }

            if !monitor.apps.isEmpty {
                Divider().padding(.vertical, 14)
                header("Apps", nil)
                HStack(spacing: 14) {
                    ForEach(monitor.apps) { app in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(app.isBusy ? Color.green : app.isOpen ? Color.secondary : Color.secondary.opacity(0.3))
                                .frame(width: 7, height: 7)
                            Text(app.name)
                                .foregroundStyle(app.isOpen ? .primary : .secondary)
                        }
                        .help(app.isBusy ? "Open and busy" : app.isOpen ? "Open" : "Closed")
                    }
                }
                .padding(.top, 4)
            }

            Divider().padding(.vertical, 14)
            controls
        }
        .padding(22)
        .frame(width: 380)
    }

    private var statusRow: some View {
        HStack(spacing: 14) {
            Label(keeper.lidClosedOK ? "Awake, lid closed" : keeper.isAwake ? "Awake" : "Can sleep", systemImage: keeper.isAwake ? "point.3.filled.connected.trianglepath.dotted" : "point.3.connected.trianglepath.dotted")
            Label(keeper.onHotspot ? "Hotspot" : keeper.wifiOK ? "Wi-Fi" : "No Wi-Fi", systemImage: keeper.onHotspot ? "personalhotspot" : keeper.wifiOK ? "wifi" : "wifi.slash")
                .foregroundStyle(keeper.wifiOK ? Color.primary : Color.red)
            Label(heatText, systemImage: "thermometer.medium")
                .foregroundStyle(monitor.isPaused ? Color.red : monitor.thermal.rawValue >= 2 ? Color.orange : Color.primary)
        }
        .font(.system(size: 12))
        .labelStyle(.titleAndIcon)
    }

    private var heatText: String {
        guard let battery = monitor.batteryC else { return monitor.heatLabel }
        return "\(monitor.heatLabel), \(Int(battery.rounded())) °C"
    }

    private func header(_ title: String, _ count: Int?) -> some View {
        Text(count.map { "\(title) · \($0)" } ?? title)
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
            .padding(.bottom, 6)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            SwitchRow("Stay awake", isOn: Binding(get: { keeper.isAwake }, set: { keeper.setAwake($0) }))
            SwitchRow("Stay awake with the lid closed", isOn: Binding(get: { keeper.lidClosedOK }, set: { keeper.setLidClosed($0) }))
            if keeper.lidClosedOK {
                note("The Mac can sleep again at \(keeper.batteryLimit)% battery.")
            }
            if let lidNote = keeper.lidNote {
                note(lidNote)
            }
            SwitchRow("Turn Wi-Fi off and on when it drops", isOn: Binding(get: { keeper.fixesWifi }, set: { keeper.fixesWifi = $0 }))
            if !keeper.hotspotAutoJoin {
                HStack(alignment: .firstTextBaseline) {
                    note("The Mac does not join your iPhone hotspot on its own. Set “Ask to join hotspots” to Automatic.")
                    Button("Wi-Fi Settings") { keeper.openWifiSettings() }
                }
            }
            HStack {
                Text("Pause agents when hot")
                Spacer()
                Picker("Battery limit", selection: Binding(get: { monitor.batteryLimit }, set: { monitor.batteryLimit = $0 })) {
                    ForEach([36, 38, 40, 42, 45], id: \.self) { Text("\($0) °C").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!monitor.pausesWhenHot)
                .help("Agents also pause when the battery is this hot.")
                Toggle("", isOn: Binding(get: { monitor.pausesWhenHot }, set: { monitor.pausesWhenHot = $0 }))
                    .labelsHidden()
            }
            if monitor.isPaused {
                note("\(monitor.pausedCount) programs are paused. They start again after 2 minutes of cool.")
            }
            if keeper.sleepLeftOff {
                Button("Let the Mac sleep again") { keeper.allowSleepAgain() }
                note("Sleep was left off the last time Awake ran.")
            }
            SwitchRow("Open at login", isOn: Binding(get: { opensAtLogin }, set: { on in
                do {
                    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                } catch {}
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }))

            HStack {
                Button("Lock Mac") { Lock.now() }
                Spacer()
                Button("Quit Awake") {
                    keeper.setAwake(false)
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
            .padding(.top, 6)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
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
        HStack(alignment: .top, spacing: 14) {
            TaskIcon(seed: thread.id)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(thread.title)
                    .font(.system(size: 15))
                    .lineLimit(1)
                Text("\(status) · \(thread.source.rawValue)")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(elapsed(Int(now.timeIntervalSince(thread.since))))
                .font(.system(size: 14))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { open(thread.source) }
    }

    private var status: String {
        if isPaused, thread.state == .working { return "Paused for heat" }
        return thread.state == .waiting ? "Waiting" : "Working"
    }
}

struct DoneRow: View {
    let thread: AgentThread

    var body: some View {
        HStack(spacing: 14) {
            TaskIcon(seed: thread.id)
            Text(thread.title)
                .font(.system(size: 15))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(thread.state == .stopped ? "Stopped · \(thread.source.rawValue)" : thread.source.rawValue)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { open(thread.source) }
    }
}

@MainActor private func open(_ source: Source) {
    guard let id = source.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
}

private func elapsed(_ seconds: Int) -> String {
    let s = max(seconds, 0)
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m " + String(format: "%02ds", s % 60) }
    return "\(s / 3600)h " + String(format: "%02dm", s % 3600 / 60)
}
