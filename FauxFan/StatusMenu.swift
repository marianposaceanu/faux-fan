import AppKit
import Combine

/// Standard menu items only: AppKit owns layout, display selection, tracking,
/// accessibility, and the current macOS menu appearance. No hosted custom views.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let monitor: Monitor
    private var observation: AnyCancellable?
    private var tracking = false
    private var refreshPending = false
    private let temperature = NSMenuItem()
    private let average = NSMenuItem()
    private let status = NSMenuItem()
    private let power = NSMenuItem()
    private let profiles = NSMenuItem()
    private let sampling = NSMenuItem()
    private let cooling = NSMenuItem()
    private let errorItem = NSMenuItem()
    private let automation = NSMenuItem()
    private let permission = NSMenuItem()
    private let visibility = NSMenuItem()
    private let quit = NSMenuItem()
    private let sensors = NSMenu(title: "CPU sensors")
    private let onHide: () -> Void

    init(monitor: Monitor, onHide: @escaping () -> Void = {}) {
        self.monitor = monitor
        self.onHide = onHide
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        sensors.autoenablesItems = false
        menu.addItem(info("Faux Fan · \(monitor.hardware.name)"))
        menu.addItem(.separator())
        for item in [temperature, average, status, power, profiles, sampling, cooling, errorItem] {
            item.isEnabled = false
            menu.addItem(item)
        }
        let sensorItem = NSMenuItem(title: "CPU sensors", action: nil, keyEquivalent: "")
        sensorItem.submenu = sensors
        menu.addItem(sensorItem)
        let policy = NSMenuItem(title: "Cooling policy", action: nil, keyEquivalent: "")
        let details = NSMenu()
        details.addItem(info("Enable: above 80°C for 6 seconds"))
        details.addItem(info("At 90°C: enable immediately"))
        details.addItem(info("Recover: below 70°C for 45 seconds"))
        details.addItem(info("Minimum hold: 2 minutes; up to 10 on rebound"))
        policy.submenu = details
        menu.addItem(policy)
        menu.addItem(.separator())
        automation.target = self
        automation.action = #selector(toggleAutomation)
        menu.addItem(automation)
        errorItem.target = self
        errorItem.action = #selector(showError)
        permission.title = "Remove permission…"
        permission.target = self
        permission.action = #selector(removePermission)
        menu.addItem(permission)
        menu.addItem(.separator())
        visibility.title = "Show menu-bar icon"
        visibility.state = .on
        visibility.target = self
        visibility.action = #selector(hideInterface)
        menu.addItem(visibility)
        quit.title = "Stop cooling & quit"
        quit.keyEquivalent = "q"
        quit.target = NSApplication.shared
        quit.action = #selector(NSApplication.terminate(_:))
        menu.addItem(quit)
        refresh()
        observation = monitor.objectWillChange.sink { [weak self] _ in
            guard let self, self.tracking, !self.refreshPending else { return }
            self.refreshPending = true
            // Published emits before mutation. Read the completed state next turn,
            // including during native menu tracking, without rebuilding the menu.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshPending = false
                    // Keep the last complete snapshot while a poll/operation is
                    // in flight. The busy=false publication refreshes on completion.
                    if self.tracking && !self.monitor.busy { self.refresh() }
                }
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        monitor.setMenuVisible(true)
        tracking = true
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        tracking = false
        monitor.setMenuVisible(false)
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func refresh() {
        set(temperature, \.title, "CPU temperature: " + (monitor.sample.hottest.map { String(format: "%.1f°C", $0) } ?? "Unavailable"))
        set(average, \.title, "CPU average: " + (monitor.sample.average.map { String(format: "%.1f°C", $0) } ?? "Unavailable"))
        set(status, \.title, monitor.status)
        set(power, \.title, "Low Power Mode: \(monitor.lowPowerActive ? "On" : "Off")")
        set(profiles, \.title, monitor.settings.map {
            "Battery: \($0.battery ? "Low" : "Normal") · Charger: \($0.charger ? "Low" : "Normal")"
        } ?? "Power profiles unavailable")
        set(sampling, \.title, monitor.nextPollInterval.map { "Sampling every \(Int($0)) seconds" } ?? "Sampling paused while menu is closed")
        set(cooling, \.title, "Minimum cooling period: \(Int(monitor.holdDuration / 60)) minutes")
        set(cooling, \.isHidden, !monitor.ownsLowPower)
        set(errorItem, \.title, monitor.error == nil ? "" : "Needs attention…")
        set(errorItem, \.isHidden, monitor.error == nil)
        set(errorItem, \.isEnabled, monitor.error != nil)
        set(automation, \.title, monitor.enabled ? "Pause automation & restore" : "Enable automatic cooling…")
        set(automation, \.state, monitor.enabled ? .on : .off)
        set(automation, \.isEnabled, !monitor.busy && monitor.hardware.supported && (monitor.enabled || monitor.sample.hottest != nil))
        set(permission, \.isEnabled, !monitor.busy && !monitor.preview && FileManager.default.fileExists(atPath: PowerControl.permissionPath))
        set(visibility, \.isEnabled, !monitor.busy && (monitor.connected || monitor.preview))
        set(quit, \.isEnabled, !monitor.busy)
        let keys = monitor.sample.values.keys.sorted()
        if sensors.items.compactMap({ $0.representedObject as? String }) != keys || sensors.items.isEmpty {
            sensors.removeAllItems()
            for key in keys {
                let item = info(key)
                item.representedObject = key
                sensors.addItem(item)
            }
            if keys.isEmpty { sensors.addItem(info("No valid CPU readings")) }
        }
        for item in sensors.items {
            if let key = item.representedObject as? String, let value = monitor.sample.values[key] {
                set(item, \.title, String(format: "%@: %.1f°C", key, value))
            }
        }
    }

    private func set<Value: Equatable>(_ item: NSMenuItem, _ property: ReferenceWritableKeyPath<NSMenuItem, Value>, _ value: Value) {
        // AppKit can invalidate a menu even when a setter receives the same value.
        if item[keyPath: property] != value { item[keyPath: property] = value }
    }

    @objc private func toggleAutomation() { monitor.toggleAutomation() }
    @objc private func removePermission() { monitor.removePermission() }
    @objc private func hideInterface() { onHide() }
    @objc private func showError() {
        let alert = NSAlert()
        alert.messageText = "Faux Fan needs attention"
        alert.informativeText = monitor.error ?? "No current error."
        alert.runModal()
    }

    static func icon(lowPowerActive: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: 14, height: 18), flipped: false) { _ in
            (lowPowerActive ? NSColor.systemOrange : NSColor.labelColor).setFill()
            // A compact, rounded half-fan, with clear space around the hub.
            for angle: CGFloat in [-60, 0, 60] {
                let path = NSBezierPath()
                path.move(to: NSPoint(x: 0, y: 1.7))
                path.curve(to: NSPoint(x: -1.1, y: 5.2),
                           controlPoint1: NSPoint(x: -0.55, y: 2), controlPoint2: NSPoint(x: -1.45, y: 4.4))
                path.curve(to: NSPoint(x: 1.1, y: 5.2),
                           controlPoint1: NSPoint(x: -1.1, y: 6.5), controlPoint2: NSPoint(x: 1.1, y: 6.5))
                path.curve(to: NSPoint(x: 0, y: 1.7),
                           controlPoint1: NSPoint(x: 1.45, y: 4.4), controlPoint2: NSPoint(x: 0.55, y: 2))
                path.close()
                let transform = AffineTransform(translationByX: 7, byY: 6)
                var rotation = AffineTransform(rotationByDegrees: angle)
                rotation.append(transform)
                path.transform(using: rotation)
                path.fill()
            }
            NSBezierPath(ovalIn: NSRect(x: 6, y: 5, width: 2, height: 2)).fill()
            return true
        }
        image.isTemplate = !lowPowerActive
        return image
    }
}
