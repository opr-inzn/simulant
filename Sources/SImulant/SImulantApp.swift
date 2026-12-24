import CoreImage.CIFilterBuiltins
import ServiceManagement
import SwiftUI

@main
@MainActor
enum SImulantApp {
    static func main() {
        if PauseWatcher.runIfAsked() { return }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        let signals = quitOnSignals()
        withExtendedLifetime((delegate, signals)) { app.run() }
    }

    // kill, pkill and killall end a program without a word to it. They quit SImulant like its Quit button instead, so it undoes what it set.
    private static func quitOnSignals() -> [any DispatchSourceSignal] {
        [SIGTERM, SIGINT, SIGHUP].map { name in
            // An empty handler and not SIG_IGN, which the programs SImulant starts would inherit.
            signal(name) { _ in }
            let source = DispatchSource.makeSignalSource(signal: name, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            source.resume()
            return source
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: StatusController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let monitor = Monitor()
        let keeper = Keeper(agentsWork: { monitor.agentsWork })
        status = StatusController(keeper: keeper, monitor: monitor, updater: Updater())
    }
}

struct Panel: View {
    let keeper: Keeper
    let monitor: Monitor
    let updater: Updater
    let state: PanelState
    @State private var opensAtLogin = false
    // Done and Settings open expanded, and open again whenever the panel closes. The wake link folds away.
    @State private var showsDone = true
    @State private var showsSettings = true
    @State private var showsWakeLink = false

    var body: some View {
        // The window stops at the bottom of the screen, so a panel taller than that, as with the wake link open, scrolls.
        // A ScrollView asks for its content's full height, so the height is capped here too. Otherwise SwiftUI stretches the window past the screen, with a gap above the content.
        ScrollView {
            content
        }
        .scrollBounceBehavior(.basedOnSize)
        // Keeps the content at the top while the window catches up with a new height. Centered, it jumped when a section folded.
        .frame(minHeight: 0, maxHeight: state.maxHeight, alignment: .top)
        .environment(\.panelIsShown, state.isShown)
        .onChange(of: state.isShown) { _, shown in
            keeper.isPanelOpen = shown
            if shown {
                Task {
                    let enabled = await Task.detached { SMAppService.mainApp.status == .enabled }.value
                    if opensAtLogin != enabled { opensAtLogin = enabled }
                }
            } else {
                showsDone = true
                showsSettings = true
                showsWakeLink = false
            }
        }
        .task {
            opensAtLogin = await Task.detached { SMAppService.mainApp.status == .enabled }.value
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            TimelineView(.animation(minimumInterval: 1, paused: !state.isShown)) { context in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        header("Active")
                        Spacer()
                        updateLink
                    }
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
                    SleepReasons(keeper: keeper, monitor: monitor, now: context.date)
                }
            }

            if !monitor.done.isEmpty {
                Divider().padding(.vertical, 8)
                foldingHeader("Done", isOpen: $showsDone)
                if showsDone {
                VStack(alignment: .leading, spacing: 12) {
                    TimelineView(.animation(minimumInterval: 30, paused: !state.isShown)) { context in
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
    }

    // Top right: a quiet check icon, or an accent pill once a new version is downloaded or found.
    private var updateLink: some View {
        Group {
            if updater.isEnabled {
                if let version = updater.ready ?? updater.available {
                    Button { updater.update() } label: {
                        Label("Update", systemImage: "arrow.down")
                            .labelStyle(PillLabelStyle())
                    }
                    .help(updater.ready != nil ? "SImulant \(version) is downloaded. Installs it and opens SImulant again." : "SImulant \(version) is available.")
                } else {
                    CheckForUpdateButton(isChecking: !updater.canCheck, isShown: state.isShown) { updater.update() }
                        .help("SImulant \(Updater.version). Check for Update")
                }
            }
        }
        .buttonStyle(NoPressButtonStyle())
    }

    private func header(_ title: String) -> some View {
        Text(title)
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
                WakeLink(link: link, alertTopic: keeper.alertTopic, isAsking: keeper.isAsking) { keeper.resetWakeLink() }
            }
            if let wakeLinkNote = keeper.wakeLinkNote {
                note(wakeLinkNote)
            }
            SwitchRow("Reconnect Wi-Fi when it drops", isOn: Binding(get: { keeper.fixesWifi }, set: { keeper.fixesWifi = $0 }))
            SwitchRow("Pause agents when hot, lid closed", isOn: Binding(get: { monitor.pausesWhenHot }, set: { monitor.pausesWhenHot = $0 }))
            if monitor.pausesWhenHot {
                HStack(spacing: 4) {
                    Text("Pause when battery reaches")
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
                .help("With the lid closed, agents pause when macOS says the Mac is hot, or when the battery reaches this temperature. With the lid open they keep working.")
            }
            if monitor.isPaused {
                note("\(monitor.pausedCount) programs are paused. They start again after 2 minutes of cool, or when you open the lid.")
            }
            if updater.isEnabled {
                SwitchRow("Check for updates", isOn: Binding(get: { updater.checksAutomatically }, set: { updater.setChecksAutomatically($0) }))
                    .help("Every 6 hours SImulant asks GitHub for a newer version and downloads it, and Update appears at the top. It installs only updates signed with SImulant's key.")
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
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .controlSize(.regular)
            .padding(.top, 8)
        }
        .font(.system(size: 12))
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    // A note belongs to the setting above it, so it sits closer to it than the settings sit to each other.
    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.top, -6)
    }
}

// What keeps the Mac from sleeping right now. The header says what happens, the rows say why: SImulant's own reasons first, then other apps.
struct SleepReasons: View {
    let keeper: Keeper
    let monitor: Monitor
    let now: Date

    private struct Reason {
        let symbol: String
        let text: String
        var detail = ""
        var help = ""
        // Sleep is off even with the lid closed. Otherwise only idle sleep is off.
        var lid = false
    }

    var body: some View {
        let reasons = reasons
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Sleep")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(state(reasons))
                    .foregroundStyle(reasons.isEmpty ? .secondary : .primary)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(reasons.enumerated()), id: \.offset) { _, reason in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: reason.symbol)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(reason.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        if !reason.detail.isEmpty {
                            Text(reason.detail)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .help(reason.help)
                }
                if reasons.isEmpty {
                    Text("Nothing keeps the Mac awake.")
                        .foregroundStyle(.secondary)
                }
                if keeper.sleepLeftOff {
                    Button("Let the Mac sleep again") { keeper.allowSleepAgain() }
                        .disabled(keeper.isAsking)
                        .controlSize(.small)
                        .padding(.leading, 24)
                }
            }
            .font(.system(size: 12))
        }
    }

    private func state(_ reasons: [Reason]) -> String {
        if reasons.contains(where: \.lid) { return "Off, even with the lid closed" }
        if !reasons.isEmpty { return "Off until the lid closes" }
        return "On"
    }

    private var reasons: [Reason] {
        var list: [Reason] = []
        let lidHelp = " The Mac does not sleep, even with the lid closed."
        if keeper.flagMade {
            let agents = monitor.keepingAwake
            let working = agents.filter { $0.state == .working }.count
            let waiting = agents.count - working
            if monitor.isPaused {
                list.append(Reason(symbol: "thermometer.medium", text: "Agents paused for heat", help: "They start again after 2 minutes of cool, or when you open the lid." + lidHelp, lid: true))
            } else if !agents.isEmpty {
                let text = switch (working, waiting) {
                case (_, 0): "\(working) \(working == 1 ? "agent" : "agents") working"
                case (0, _): "\(waiting) \(waiting == 1 ? "agent" : "agents") waiting"
                default: "\(working) working, \(waiting) waiting"
                }
                list.append(Reason(symbol: "sparkles", text: text, help: "Lid closed while agents work is on." + lidHelp + " A quiet Claude Code session counts for up to 30 minutes, since a long build looks the same. A T3 Code thread waiting on a background command or a subagent counts too.", lid: true))
            } else {
                let left = max(Int(keeper.lastWork.addingTimeInterval(Keeper.agentGrace).timeIntervalSince(now).rounded(.up)), 0)
                list.append(Reason(symbol: "hourglass", text: "Last agent finished", detail: "\(left / 60):" + String(format: "%02d", left % 60), help: "Agents pause between steps, so sleep stays off for 2 minutes after the last one stops." + lidHelp, lid: true))
            }
        }
        if let ends = keeper.wakeLinkEnds, ends > now {
            let minutes = Int(ends.timeIntervalSince(now) / 60) + 1
            list.append(Reason(symbol: "iphone", text: "Woken from iPhone", detail: "\(minutes) min", help: "The wake link keeps the Mac awake for 10 minutes so an agent can start." + lidHelp, lid: true))
        }
        if keeper.sleepLeftOff {
            list.append(Reason(symbol: "exclamationmark.triangle", text: "Left off when SImulant last quit", help: "SImulant quit while sleep was off and did not turn it back on.", lid: true))
        } else if !keeper.holding, keeper.sleepDisabled {
            list.append(Reason(symbol: "exclamationmark.triangle", text: "Turned off outside SImulant", help: "Something ran pmset -a disablesleep 1. pmset -a disablesleep 0 turns sleep back on.", lid: true))
        }
        if keeper.isAwake {
            list.append(Reason(symbol: "cup.and.saucer", text: "Stay awake", help: "The Mac does not sleep when idle. Closing the lid still puts it to sleep."))
        }
        let others = keeper.otherHolders
        if !others.isEmpty {
            let shown = others.count > 3 ? Array(others.prefix(2)) + ["\(others.count - 2) more"] : others
            list.append(Reason(symbol: "macwindow.on.rectangle", text: ListFormatter.localizedString(byJoining: shown), help: ListFormatter.localizedString(byJoining: others) + " ask macOS to skip idle sleep. Closing the lid still puts the Mac to sleep."))
        }
        return list
    }
}

// Opening the link on the iPhone sends a message through ntfy.sh. The sleeping Mac checks for it every 5 minutes.
struct WakeLink: View {
    let link: URL
    let alertTopic: String?
    let isAsking: Bool
    let reset: () -> Void
    private let qrImage: NSImage?
    // The shortcut with the link it was made from, so one with an old link is never handed out.
    @State private var signed: (link: URL, file: URL)?
    @State private var signing = false
    @State private var attempt = 0

    init(link: URL, alertTopic: String?, isAsking: Bool, reset: @escaping () -> Void) {
        self.link = link
        self.alertTopic = alertTopic
        self.isAsking = isAsking
        self.reset = reset
        self.qrImage = Self.qrCode(link.absoluteString)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            linkRow
            shortcutRow
            if let alertTopic {
                VStack(alignment: .leading, spacing: 4) {
                    Text("For an alert when the Mac wakes, subscribe to this topic in the ntfy app.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text(alertTopic)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        CopyButton(title: "Copy Topic", text: alertTopic)
                    }
                }
            }
        }
    }

    private var linkRow: some View {
        HStack(alignment: .top, spacing: 12) {
            if let code = qrImage {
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
                HStack(spacing: 8) {
                    CopyButton(title: "Copy Link", text: link.absoluteString)
                    Button("Reset Link…", action: reset)
                        .disabled(isAsking)
                        .help("Makes a new link, for when someone else has this one. The old link and its shortcut stop working. Asks for your password.")
                }
            }
        }
    }

    private var shortcut: URL? { signed?.link == link ? signed?.file : nil }

    // Signed as soon as the link shows, since signing takes a few seconds.
    private var shortcutRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Or run it from Siri, the Action Button or Control Centre with a shortcut.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Menu("Get Shortcut") {
                    if let shortcut {
                        Button("AirDrop to iPhone…") { WakeShortcut.airDrop(shortcut) }
                        Button("Add to Shortcuts on This Mac") { WakeShortcut.addHere(shortcut) }
                        Divider()
                        Button("Show in Finder") { WakeShortcut.showInFinder(shortcut) }
                    }
                }
                .fixedSize()
                .disabled(shortcut == nil)
                if signing {
                    ProgressView().controlSize(.small)
                    Text("Signing…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if shortcut == nil {
                    Text("Could not sign it.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .help("Signing goes through Apple, so it needs a network connection and an iCloud account.")
                    Button("Try Again") { attempt += 1 }
                }
            }
        }
        .task(id: "\(link.absoluteString) \(attempt)") {
            signing = true
            let file = await WakeShortcut.signedFile(for: link)
            // Signing goes on after a reset replaced the link, but its result no longer counts.
            guard !Task.isCancelled else { return }
            signed = file.map { (link, $0) }
            signing = false
        }
    }

    private static func qrCode(_ text: String) -> NSImage? {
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

// Says Copied with a checkmark for 2 seconds after it copied.
struct CopyButton: View {
    let title: String
    let text: String
    // Counts the copies, so another click starts the 2 seconds again.
    @State private var copies = 0
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(text, forType: .string) else { return }
            copied = true
            copies += 1
        } label: {
            // Both labels are always there, so the button keeps its width.
            ZStack {
                Text(title).opacity(copied ? 0 : 1)
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                    Text("Copied")
                }
                .opacity(copied ? 1 : 0)
            }
        }
        .accessibilityLabel(copied ? "Copied" : title)
        .task(id: copies) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
        // After a reset the new link is not the one that was copied.
        .onChange(of: text) { copied = false }
    }
}

// A button that does not dim while it is pressed, for the section headers.
struct NoPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

// A circular arrow that brightens on hover and turns while Sparkle is busy checking or downloading.
struct CheckForUpdateButton: View {
    let isChecking: Bool
    let isShown: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHovered && !isChecking ? .primary : .secondary)
                // Only while the panel is open, so a closed panel does no animation work.
                .symbolEffect(.rotate, options: .repeating, isActive: isChecking && isShown)
                .frame(width: 18, height: 18)
                .background(Circle().fill(.quaternary.opacity(isHovered && !isChecking ? 1 : 0)))
                .contentShape(Circle())
        }
        // The hover circle is wider than the glyph. This lets the circle reach into the margin, so the glyph itself lines up with the right edge.
        .padding(.trailing, -3.5)
        .disabled(isChecking)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityLabel("Check for Update")
    }
}

// An accent-filled capsule for Update, so a waiting version stands out from the grey headers.
struct PillLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
                .font(.system(size: 9, weight: .bold))
            configuration.title
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.accentColor))
        .contentShape(Capsule())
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
            TaskIcon(seed: thread.iconSeed, color: thread.color, motion: isPaused ? .none : thread.state == .working ? .spark : .wait)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(thread.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .help(thread.title)
                    Spacer(minLength: 0)
                    // A wait has its own time here, and the whole work's is under it.
                    Text(elapsed(Int(now.timeIntervalSince(thread.waitingSince ?? thread.since))))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .fixedSize()
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text([status, thread.projectName, thread.providerName].filter { !$0.isEmpty }.joined(separator: " · "))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if thread.waitingSince != nil {
                        Text(elapsed(Int(now.timeIntervalSince(thread.since))))
                            .monospacedDigit()
                            .fixedSize()
                            .help("Time since your prompt")
                    }
                }
                .font(.system(size: 11))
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
                        .fixedSize()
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
    // A T3 Code thread names the provider it runs on; a thread in Codex, Claude Code, Antigravity, Muse Code or Mistral Vibe is its own provider.
    var providerName: String { provider.isEmpty ? source.rawValue : provider }
}

extension AgentThread {
    // Each project keeps one color, like the shape of its icon, whatever agent works on it. The motion shows the state.
    var color: Color {
        var random = SeededRandom(seed: "color:" + iconSeed)
        return Self.colors[random.next(Self.colors.count)]
    }

    private static let colors = [
        Color(red: 0.98, green: 0.62, blue: 0.26), // orange
        Color(red: 0.70, green: 0.52, blue: 0.98), // purple
        Color(red: 0.40, green: 0.82, blue: 0.48), // green
        Color(red: 0.42, green: 0.60, blue: 0.98), // blue
        Color(red: 0.96, green: 0.45, blue: 0.66), // pink
        Color(red: 0.30, green: 0.80, blue: 0.86), // cyan
        Color(red: 0.97, green: 0.84, blue: 0.32), // yellow
        Color(red: 0.96, green: 0.42, blue: 0.36), // red
    ]
}

private func ago(_ seconds: Int) -> String {
    let s = max(seconds, 0)
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return s < 2 * 86400 ? "1 day ago" : "\(s / 86400) days ago"
}

private func elapsed(_ seconds: Int) -> String {
    let s = max(seconds, 0)
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m " + String(format: "%02ds", s % 60) }
    return "\(s / 3600)h " + String(format: "%02dm", s % 3600 / 60)
}
