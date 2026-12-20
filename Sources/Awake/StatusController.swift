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
    private var animation: Timer?
    private var animationStart = Date()

    private static let width: CGFloat = 340
    private static let gap: CGFloat = 5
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
            let warning = keeper.sleepLeftOff ? "exclamationmark.triangle" : monitor.isPaused ? "thermometer.high" : nil
            let working = warning == nil && monitor.active.contains { $0.state == .working }
            if working {
                startAnimation()
            } else {
                stopAnimation()
                if let warning {
                    item.button?.image = NSImage(systemSymbolName: warning, accessibilityDescription: "Awake")
                } else {
                    item.button?.image = MenuBarIcon.image(filled: keeper.isAwake, spark: nil)
                }
            }
            let count = monitor.active.count
            item.button?.title = count > 0 ? " \(count)" : ""
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateButton() }
        }
    }

    private func startAnimation() {
        guard animation == nil else { return }
        animationStart = Date()
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drawFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animation = timer
        drawFrame()
    }

    private func stopAnimation() {
        animation?.invalidate()
        animation = nil
    }

    private func drawFrame() {
        let elapsed = Date().timeIntervalSince(animationStart)
        item.button?.image = MenuBarIcon.image(filled: keeper.isAwake, spark: elapsed / MenuBarIcon.period)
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
    static let period = 2.4
    private static let size = NSSize(width: 18, height: 18)
    private static let nodes = [CGPoint(x: 3.5, y: 13.5), CGPoint(x: 14.5, y: 13.5), CGPoint(x: 9, y: 3.5)]

    static func image(filled: Bool, spark: Double?) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            draw(filled: filled, spark: spark)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Awake"
        return image
    }

    private static func draw(filled: Bool, spark: Double?) {
        let lineAlpha = spark == nil ? 1.0 : 0.55
        NSColor.black.withAlphaComponent(lineAlpha).setStroke()
        let top = NSBezierPath()
        top.move(to: nodes[0])
        top.line(to: nodes[1])
        top.lineWidth = 1.2
        top.setLineDash([1.2, 1.8], count: 2, phase: 0)
        top.stroke()
        let sides = NSBezierPath()
        sides.move(to: nodes[0])
        sides.line(to: nodes[2])
        sides.line(to: nodes[1])
        sides.lineWidth = 1.3
        sides.lineJoinStyle = .round
        sides.stroke()

        for node in nodes {
            let dot = NSBezierPath(ovalIn: NSRect(x: node.x - 2.4, y: node.y - 2.4, width: 4.8, height: 4.8))
            NSColor.black.setFill()
            NSColor.black.setStroke()
            if filled {
                dot.fill()
            } else {
                NSColor.black.withAlphaComponent(0).setFill()
                dot.lineWidth = 1.2
                dot.stroke()
            }
        }

        guard let spark else { return }
        let route = [nodes[0], nodes[2], nodes[1], nodes[0]]
        let progress = spark - spark.rounded(.down)
        let leg = min(Int(progress * 3), 2)
        let local = progress * 3 - Double(leg)
        let eased = local * local * (3 - 2 * local)
        let from = route[leg], to = route[leg + 1]
        let point = CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased)

        let trail = NSBezierPath()
        trail.move(to: from)
        trail.line(to: point)
        trail.lineWidth = 1.6
        trail.lineCapStyle = .round
        NSColor.black.setStroke()
        trail.stroke()

        NSColor.black.withAlphaComponent(0.3).setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - 3.6, y: point.y - 3.6, width: 7.2, height: 7.2)).fill()
        NSColor.black.setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - 1.8, y: point.y - 1.8, width: 3.6, height: 3.6)).fill()
    }
}
