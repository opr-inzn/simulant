import AppKit
import Observation
import SwiftUI

@MainActor
final class StatusController: NSObject {
    private let keeper: Keeper
    private let monitor: Monitor
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var panel: KeyPanel?
    private var host: NSHostingController<Panel>?
    private var sizeObservation: NSKeyValueObservation?
    private var outsideClicks: Any?
    private var closedAt = Date.distantPast
    private var top: CGFloat = 0
    private var left: CGFloat = 0
    private var bottomLimit: CGFloat = 0

    private static let width: CGFloat = 340
    private static let gap: CGFloat = 1
    private static let radius: CGFloat = 14

    init(keeper: Keeper, monitor: Monitor) {
        self.keeper = keeper
        self.monitor = monitor
        super.init()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        updateButton()
    }

    private func updateButton() {
        withObservationTracking {
            if let warning = keeper.sleepLeftOff ? "exclamationmark.triangle" : monitor.isPaused ? "thermometer.high" : nil {
                item.button?.image = NSImage(systemSymbolName: warning, accessibilityDescription: "Awake")?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .large))
            } else {
                item.button?.image = MenuBarIcon.image
            }
            let count = monitor.active.count
            item.button?.title = count > 0 ? " \(count)" : ""
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateButton() }
        }
    }

    @objc private func toggle() {
        if panel != nil {
            close()
        } else if Date().timeIntervalSince(closedAt) > 0.3 {
            open()
        }
    }

    private func open() {
        guard let button = item.button, let buttonWindow = button.window, let screen = buttonWindow.screen else { return }
        let host = NSHostingController(rootView: Panel(keeper: keeper, monitor: monitor))
        host.sizingOptions = .preferredContentSize

        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = Self.radius
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        host.view.autoresizingMask = [.width, .height]
        background.addSubview(host.view)

        let panel = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = background
        panel.onCancel = { [weak self] in self?.close() }

        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        top = min(buttonFrame.minY, screen.visibleFrame.maxY) - Self.gap
        left = min(max(buttonFrame.midX - Self.width / 2, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - Self.width - 8)
        bottomLimit = screen.visibleFrame.minY + 8
        self.host = host
        self.panel = panel
        host.view.frame = NSRect(x: 0, y: 0, width: Self.width, height: 400)
        let fitted = host.sizeThatFits(in: NSSize(width: Self.width, height: 10_000))
        place(fitted.height > 0 ? fitted : NSSize(width: Self.width, height: 600))
        sizeObservation = host.observe(\.preferredContentSize, options: [.new]) { [weak self] controller, _ in
            MainActor.assumeIsolated { self?.place(controller.preferredContentSize) }
        }
        panel.makeKeyAndOrderFront(nil)
        button.highlight(true)

        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
    }

    private func place(_ size: CGSize) {
        guard let panel, let host, size.height > 0 else { return }
        let height = min(size.height, top - bottomLimit)
        panel.setFrame(NSRect(x: left, y: top - height, width: Self.width, height: height), display: true)
        host.view.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: height))
        panel.invalidateShadow()
    }

    private func close() {
        guard let panel else { return }
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        sizeObservation = nil
        panel.orderOut(nil)
        panel.contentView = nil
        self.panel = nil
        host = nil
        item.button?.highlight(false)
        closedAt = Date()
    }
}

final class KeyPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

enum MenuBarIcon {
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let center = CGPoint(x: rect.midX, y: rect.midY + 0.6)
            NSColor.black.set()
            for degrees in [125.0, 55.0, 192.0, -12.0, -90.0] {
                let angle = degrees * .pi / 180
                let end = CGPoint(x: center.x + 6.6 * cos(angle), y: center.y + 6.6 * sin(angle))
                let arm = NSBezierPath()
                arm.move(to: CGPoint(x: center.x + 2.6 * cos(angle), y: center.y + 2.6 * sin(angle)))
                arm.line(to: CGPoint(x: center.x + 4.9 * cos(angle), y: center.y + 4.9 * sin(angle)))
                arm.lineWidth = 1.4
                arm.lineCapStyle = .round
                arm.stroke()
                let tip = NSBezierPath(ovalIn: NSRect(x: end.x - 1.7, y: end.y - 1.7, width: 3.4, height: 3.4))
                tip.lineWidth = 1.2
                tip.stroke()
            }
            let hub = NSBezierPath(rect: NSRect(x: center.x - 2.6, y: center.y - 2.6, width: 5.2, height: 5.2))
            hub.append(NSBezierPath(ovalIn: NSRect(x: center.x - 1.4, y: center.y - 1.4, width: 2.8, height: 2.8)))
            hub.windingRule = .evenOdd
            hub.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Awake"
        return image
    }()
}
