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
    private let settingsItem = NSMenuItem()
    private let visibility = NSMenuItem()
    private let quit = NSMenuItem()
    private let sensors = NSMenu(title: "CPU sensors")
    // Rebuilt from the core's effective settings on every refresh; a configured
    // core must never be described by the compiled defaults.
    private let policyArm = NSMenuItem()
    private let policyImmediate = NSMenuItem()
    private let policyRecover = NSMenuItem()
    private let policyHold = NSMenuItem()
    private let onHide: () -> Void
    private let onSettings: () -> Void

    init(monitor: Monitor, onHide: @escaping () -> Void = {}, onSettings: @escaping () -> Void = {}) {
        self.monitor = monitor
        self.onHide = onHide
        self.onSettings = onSettings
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
        sensorItem.image = Self.symbol("thermometer", "CPU sensors")
        sensorItem.submenu = sensors
        menu.addItem(sensorItem)
        let policy = NSMenuItem(title: "Cooling policy", action: nil, keyEquivalent: "")
        policy.image = Self.symbol("slider.horizontal.3", "Cooling policy")
        let details = NSMenu()
        details.autoenablesItems = false
        for item in [policyArm, policyImmediate, policyRecover, policyHold] {
            item.isEnabled = false
            details.addItem(item)
        }
        policy.submenu = details
        menu.addItem(policy)
        menu.addItem(.separator())
        automation.image = Self.symbol(Self.coolingSymbolName, "Automatic cooling")
        automation.target = self
        automation.action = #selector(toggleAutomation)
        menu.addItem(automation)
        errorItem.image = Self.symbol("exclamationmark.triangle", "Needs attention")
        errorItem.target = self
        errorItem.action = #selector(showError)
        permission.title = "Remove permission…"
        permission.image = Self.symbol("key", "Remove permission")
        permission.target = self
        permission.action = #selector(removePermission)
        menu.addItem(permission)
        menu.addItem(.separator())
        // The standard macOS Settings item and its standard shortcut. Opening it
        // creates the window; closing it releases it again.
        settingsItem.title = "Settings…"
        settingsItem.image = Self.symbol("gearshape", "Settings")
        settingsItem.keyEquivalent = ","
        settingsItem.keyEquivalentModifierMask = .command
        settingsItem.target = self
        settingsItem.action = #selector(showSettings)
        menu.addItem(settingsItem)
        visibility.title = "Show menu-bar icon"
        // The image and the checkmark are separate columns: the symbol names the
        // action, the state still reports whether the icon is currently shown.
        visibility.image = Self.symbol("menubar.rectangle", "Show menu-bar icon")
        visibility.state = .on
        visibility.target = self
        visibility.action = #selector(hideInterface)
        menu.addItem(visibility)
        quit.title = "Stop cooling & quit"
        // No image here on purpose: AppKit draws its own glyph on a terminate:
        // item and ignores one set here. The two items above carry symbols so
        // this section's titles line up with the rest of the menu rather than
        // being indented by that automatic glyph alone.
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
        let thermal = monitor.thermalSettings
        set(policyArm, \.title, "Enable: above \(ThermalSettings.number(thermal.startCelsius))°C for \(ThermalSettings.number(ThermalSettings.armingWindow)) seconds")
        set(policyImmediate, \.title, "Fixed safeguard: at \(ThermalSettings.number(ThermalSettings.immediateCelsius))°C or higher, skip the wait")
        set(policyRecover, \.title, "Recover: below \(ThermalSettings.number(thermal.recoveryCelsius))°C for \(ThermalSettings.number(ThermalSettings.recoveryWindow)) seconds")
        set(policyHold, \.title, holdSummary(thermal))
        set(temperature, \.title, "CPU temperature: " + (monitor.sample.hottest.map { String(format: "%.1f°C", $0) } ?? "Unavailable"))
        set(average, \.title, "CPU average: " + (monitor.sample.average.map { String(format: "%.1f°C", $0) } ?? "Unavailable"))
        set(status, \.title, "Cooling: " + monitor.status)
        set(power, \.title, "Low Power Mode: \(monitor.lowPowerActive ? "On" : "Off")")
        set(profiles, \.title, monitor.settings.map {
            "Battery: \($0.battery ? "Low" : "Normal") · Charger: \($0.charger ? "Low" : "Normal")"
        } ?? "Power profiles unavailable")
        set(sampling, \.title, monitor.nextPollInterval.map { "Sampling every \(Int($0)) seconds" } ?? "Sampling paused while menu is closed")
        set(cooling, \.title, "Minimum cooling period: " + (monitor.holdDuration.truncatingRemainder(dividingBy: 60) == 0 ? "\(ThermalSettings.number(monitor.holdDuration / 60)) minutes" : "\(ThermalSettings.number(monitor.holdDuration)) seconds"))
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

    /// Minutes when the configured hold divides evenly, otherwise seconds, so a
    /// 90-second hold is not rounded away to "1 minute".
    private func holdSummary(_ thermal: ThermalSettings) -> String {
        let base = thermal.minimumHoldSeconds
        let unit = base.truncatingRemainder(dividingBy: 60) == 0
            ? "\(ThermalSettings.number(base / 60)) \(base == 60 ? "minute" : "minutes")" : "\(ThermalSettings.number(base)) seconds"
        let cap = ThermalSettings.number(thermal.maximumHoldSeconds / 60)
        var text = "Minimum hold: \(unit); up to \(cap) minutes on rebound"
        if monitor.pendingHold > 0 {
            text += " · \(ThermalSettings.number(monitor.pendingHold))s pending next cycle"
        }
        return text
    }

    private func set<Value: Equatable>(_ item: NSMenuItem, _ property: ReferenceWritableKeyPath<NSMenuItem, Value>, _ value: Value) {
        // AppKit can invalidate a menu even when a setter receives the same value.
        if item[keyPath: property] != value { item[keyPath: property] = value }
    }

    @objc private func toggleAutomation() { monitor.toggleAutomation() }
    @objc private func removePermission() { monitor.removePermission() }
    @objc private func hideInterface() { onHide() }
    @objc private func showSettings() { onSettings() }
    @objc private func showError() {
        let alert = NSAlert()
        alert.messageText = "Faux Fan needs attention"
        alert.informativeText = monitor.error ?? "No current error."
        alert.runModal()
    }

    /// A stock SF Symbol, template-rendered so AppKit picks the menu's own
    /// colour, size and highlight treatment. Every item that does something
    /// carries one: macOS reserves the image column per section, so a section
    /// where only some items have an image draws its titles out of line with
    /// the rest of the menu.
    static func symbol(_ name: String, _ description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        image?.isTemplate = true
        return image
    }

    /// The menu-bar icon is the same stock symbol the "Enable automatic cooling"
    /// item carries, so the icon and the action it reflects never drift apart.
    /// Paused automation keeps that snowflake and badges its lower-right corner
    /// with a small pause mark: `snowflake.slash` draws a full-height stroke
    /// across the glyph, which is cramped at status-item size. The badge is a
    /// disc with the stock `pause.fill` symbol punched straight out of it, so
    /// the bars stay clear in the template state and in the Low Power yellow
    /// alike. Both symbols shipped in SF Symbols 4, long before this app's
    /// macOS 26 deployment target, so neither needs a fallback glyph.
    static let coolingSymbolName = "snowflake"
    static let pausedBadgeSymbolName = "pause.fill"
    /// Sized for the compact 18pt status item: the snowflake is 16 points high
    /// here and the badge is drawn inside that same box, so the paused and
    /// enabled states are the same size and neither changes the item's width.
    static let iconPointSize: CGFloat = 13
    static let badgeDiameter: CGFloat = 7.5
    /// Transparent clearance punched around the badge. The icon is a template
    /// image, so macOS fills every opaque pixel with one colour; without this
    /// gap the badge would merge into the snowflake's lower-right arm.
    static let badgeClearance: CGFloat = 1

    /// Battery fill sampled from the Tahoe reference screenshot, in sRGB.
    /// This is a fixed visual match, not a private system battery-color API.
    static let lowPowerColor = NSColor(srgbRed: 1, green: 219.0 / 255, blue: 78.0 / 255, alpha: 1)

    /// Low Power Mode uses battery yellow, which is the one
    /// state that is not template-rendered; every other state hands the menu
    /// bar's own colour, contrast and highlight treatment back to macOS.
    static func icon(enabled: Bool, lowPowerActive: Bool = false) -> NSImage {
        var configuration = NSImage.SymbolConfiguration(pointSize: iconPointSize, weight: .regular)
        if lowPowerActive {
            configuration = configuration.applying(NSImage.SymbolConfiguration(paletteColors: [lowPowerColor]))
        }
        let description = enabled
            ? "Faux Fan · automatic cooling enabled" : "Faux Fan · automatic cooling paused"
        let base = NSImage(systemSymbolName: coolingSymbolName, accessibilityDescription: description)?
            .withSymbolConfiguration(configuration)
            ?? NSImage(size: NSSize(width: iconPointSize, height: iconPointSize))
        let image = enabled ? base : badged(base, lowPowerActive: lowPowerActive, description: description)
        image.isTemplate = !lowPowerActive
        return image
    }

    /// Composites the pause badge into the snowflake's own box at AppKit's
    /// native resolution. The clearance ring is erased before the disc is drawn,
    /// so the two marks stay separate once macOS flattens a template image to a
    /// single colour, and the bars are erased out of the disc rather than drawn
    /// on top of it, so they read as clear at either colour.
    private static func badged(_ base: NSImage, lowPowerActive: Bool, description: String) -> NSImage {
        let size = base.size
        let badgeRect = NSRect(x: size.width - badgeDiameter, y: 0,
                               width: badgeDiameter, height: badgeDiameter)
        let bars = NSImage(systemSymbolName: pausedBadgeSymbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: badgeDiameter * 0.62,
                                                                 weight: .black))
        let image = NSImage(size: size, flipped: false) { bounds in
            base.draw(in: bounds)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: badgeRect.insetBy(dx: -badgeClearance, dy: -badgeClearance)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            (lowPowerActive ? lowPowerColor : NSColor.black).setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
            if let bars {
                let barsRect = NSRect(x: badgeRect.midX - bars.size.width / 2,
                                      y: badgeRect.midY - bars.size.height / 2,
                                      width: bars.size.width, height: bars.size.height)
                bars.draw(in: barsRect, from: .zero, operation: .destinationOut, fraction: 1)
            }
            return true
        }
        image.accessibilityDescription = description
        return image
    }
}
