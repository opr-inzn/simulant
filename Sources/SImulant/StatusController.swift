import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class PanelState {
    var isShown = false
    // The space between the menu bar and the bottom of the screen.
    var maxHeight = CGFloat.infinity
}

@MainActor
final class StatusController: NSObject {
    private let keeper: Keeper
    private let monitor: Monitor
    private let updater: Updater
    private let panelState = PanelState()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var panel: KeyPanel?
    private var host: NSHostingController<Panel>?
    private var sizeObservation: NSKeyValueObservation?
    private var outsideClicks: Any?
    private var isOpen = false
    private var top: CGFloat = 0
    private var left: CGFloat = 0
    private var bottomLimit: CGFloat = 0

    private static let width: CGFloat = 340
    private static let gap: CGFloat = 1
    private static let radius: CGFloat = 14

    init(keeper: Keeper, monitor: Monitor, updater: Updater) {
        self.keeper = keeper
        self.monitor = monitor
        self.updater = updater
        super.init()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        // Open on press like a menu does. On release the button would only drop its pressed look while the panel is still being built.
        item.button?.sendAction(on: [.leftMouseDown])
        item.button?.imagePosition = .imageLeading
        updateButton()
        makePanel()
        NotificationCenter.default.addObserver(forName: .simulantPanelShouldClose, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    private func updateButton() {
        withObservationTracking {
            if keeper.sleepLeftOff {
                item.button?.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "SImulant")?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .large))
            } else {
                item.button?.image = monitor.isPaused ? MenuBarIcon.warning : MenuBarIcon.image
            }
            let count = monitor.active.count
            item.button?.title = count > 0 ? " \(count)" : ""
            item.button?.highlight(isOpen)
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateButton() }
        }
    }

    @objc private func toggle() {
        if isOpen {
            close()
        } else {
            open()
        }
        // The button clears its highlight when the click ends, so set it once the click is over.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.item.button?.highlight(self.isOpen)
            }
        }
    }

    // The panel is built once and kept, so a click only has to show it. Building the SwiftUI view on each click took about 130 ms.
    private func makePanel() {
        let host = NSHostingController(rootView: Panel(keeper: keeper, monitor: monitor, updater: updater, state: panelState))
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

        let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 400), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = background
        panel.onCancel = { [weak self] in self?.close() }

        self.host = host
        self.panel = panel
        host.view.frame = NSRect(x: 0, y: 0, width: Self.width, height: 400)
        host.view.layoutSubtreeIfNeeded()
        sizeObservation = host.observe(\.preferredContentSize, options: [.new]) { [weak self] controller, _ in
            MainActor.assumeIsolated {
                guard let self, self.isOpen else { return }
                self.place(controller.preferredContentSize)
            }
        }
    }

    private func open() {
        guard let button = item.button, let buttonWindow = button.window, let screen = buttonWindow.screen else { return }
        if panel == nil { makePanel() }
        guard let panel, let host else { return }

        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        top = min(buttonFrame.minY, screen.visibleFrame.maxY) - Self.gap
        left = min(max(buttonFrame.midX - Self.width / 2, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - Self.width - 8)
        bottomLimit = screen.visibleFrame.minY + 8
        panelState.maxHeight = top - bottomLimit
        isOpen = true
        keeper.isPanelOpen = true
        keeper.refresh()
        panelState.isShown = true
        host.view.layoutSubtreeIfNeeded()
        let size = host.preferredContentSize
        place(size.height > 0 ? size : NSSize(width: Self.width, height: 600))
        panel.makeKeyAndOrderFront(nil)
        button.highlight(true)

        // Since macOS 26 Control Centre draws the menu bar items, so a click on SImulant's own icon can arrive here too. The button's action handles that click.
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, self.isOpen, !self.isOnButton(location) else { return }
                self.close()
            }
        }
    }

    private func isOnButton(_ point: NSPoint) -> Bool {
        guard let button = item.button, let window = button.window else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(point)
    }

    private func place(_ size: CGSize) {
        guard let panel, let host, size.height > 0 else { return }
        let height = min(size.height, top - bottomLimit)
        panel.setFrame(NSRect(x: left, y: top - height, width: Self.width, height: height), display: true)
        host.view.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: height))
        panel.invalidateShadow()
    }

    private func close() {
        guard isOpen else { return }
        isOpen = false
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        panel?.orderOut(nil)
        panelState.isShown = false
        item.button?.highlight(false)
    }
}

extension Notification.Name {
    static let simulantPanelShouldClose = Notification.Name("simulantPanelShouldClose")
}

final class KeyPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

enum MenuBarIcon {
    static let image = make(warns: false)
    // The same icon with a small warning sign, while agents are paused for heat.
    static let warning = make(warns: true)

    private static func make(warns: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: warns ? 21 : 18, height: 18), flipped: false) { _ in
            let rect = NSRect(x: 0, y: 0, width: 18, height: 18)
            // In a layer of its own, so the warning sign cuts its gap out of the icon only.
            let context = NSGraphicsContext.current?.cgContext
            context?.beginTransparencyLayer(auxiliaryInfo: nil)
            defer { context?.endTransparencyLayer() }
            // Same proportions as the app icon: long arms, small rings, every hole the same size.
            let reach = 7.0, ringRadius = 1.3, ringWidth = 1.0, hubHalf = 1.9, hole = ringRadius - ringWidth / 2
            let center = CGPoint(x: rect.midX, y: rect.midY + 0.64)
            NSColor.black.set()
            for degrees in [125.0, 55.0, 192.0, -12.0, -90.0] {
                let angle = degrees * .pi / 180
                let end = CGPoint(x: center.x + reach * cos(angle), y: center.y + reach * sin(angle))
                let arm = NSBezierPath()
                // Starts inside the hub but clear of its hole, ends at the ring's outer edge.
                arm.move(to: CGPoint(x: center.x + 1.4 * cos(angle), y: center.y + 1.4 * sin(angle)))
                arm.line(to: CGPoint(x: center.x + (reach - ringRadius) * cos(angle), y: center.y + (reach - ringRadius) * sin(angle)))
                arm.lineWidth = 1.1
                arm.lineCapStyle = .butt
                arm.stroke()
                let tip = NSBezierPath(ovalIn: NSRect(x: end.x - ringRadius, y: end.y - ringRadius, width: ringRadius * 2, height: ringRadius * 2))
                tip.lineWidth = ringWidth
                tip.stroke()
            }
            let hub = NSBezierPath(rect: NSRect(x: center.x - hubHalf, y: center.y - hubHalf, width: hubHalf * 2, height: hubHalf * 2))
            hub.append(NSBezierPath(ovalIn: NSRect(x: center.x - hole, y: center.y - hole, width: hole * 2, height: hole * 2)))
            hub.windingRule = .evenOdd
            hub.fill()
            if warns { drawWarning() }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = warns ? "SImulant, agents paused for heat" : "SImulant"
        return image
    }

    private static func drawWarning() {
        let triangle = NSBezierPath()
        triangle.move(to: CGPoint(x: 11.2, y: 1.4))
        triangle.line(to: CGPoint(x: 19.8, y: 1.4))
        triangle.line(to: CGPoint(x: 15.5, y: 8.8))
        triangle.close()
        triangle.lineJoinStyle = .round
        func cut(_ draw: () -> Void) {
            NSGraphicsContext.current?.compositingOperation = .clear
            draw()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
        }
        cut {
            triangle.lineWidth = 4
            triangle.stroke()
            triangle.fill()
        }
        triangle.lineWidth = 1.6
        triangle.stroke()
        triangle.fill()
        cut {
            NSBezierPath(roundedRect: NSRect(x: 14.9, y: 3.7, width: 1.2, height: 3.5), xRadius: 0.6, yRadius: 0.6).fill()
            NSBezierPath(ovalIn: NSRect(x: 14.8, y: 1.6, width: 1.4, height: 1.4)).fill()
        }
    }
}
