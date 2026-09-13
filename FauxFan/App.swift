import AppKit
import Combine

@main
struct FauxFanApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: StatusMenu!
    private var monitor: Monitor!
    private var powerObservation: AnyCancellable?
    private var automationObservation: AnyCancellable?
    /// What the status item is currently drawing. The icon is only replaced when
    /// the state it reports actually changed, so neither a power notification nor
    /// a published snapshot redraws the menu bar for nothing.
    private var iconState: IconState?

    private struct IconState: Equatable {
        let enabled: Bool
        let lowPowerActive: Bool
    }
    /// Created on first use and released when the window closes, so an app that
    /// never opens Settings carries none of its cost.
    private var settingsWindow: SettingsWindowController?
    private var leavingCoreRunning = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent two running copies from competing over the global setting.
        if let identifier = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: identifier).count > 1 {
            NSApp.terminate(nil)
            return
        }
        let arguments = CommandLine.arguments
        let state = arguments.firstIndex(of: "--preview-state").flatMap {
            arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil
        }
        monitor = Monitor(preview: state != nil)
        if let state {
            // Native menu fixtures, with no preferences or power-setting writes.
            monitor.enabled = state == "cooling"
            monitor.ownsLowPower = state == "cooling"
            monitor.settings = PowerSettings(battery: monitor.ownsLowPower, charger: monitor.ownsLowPower)
            monitor.sample = TemperatureSample(values: state == "unavailable" ? [:] : ["Tp01": state == "cooling" ? 74 : 48, "Te05": state == "cooling" ? 68 : 44])
            if state == "unavailable" { monitor.error = "CPU sensors are unavailable. No automatic power changes will be made until valid readings return." }
        }
        statusItem = NSStatusBar.system.statusItem(withLength: 18)
        updateIcon()
        powerObservation = NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
        // The icon reports automation as well as Low Power Mode, so it follows
        // the published value rather than waiting for the next poll. `@Published`
        // emits before the property is assigned, which is why the new value is
        // read from the publisher instead of from the monitor.
        automationObservation = monitor.$enabled.removeDuplicates().sink { [weak self] enabled in
            MainActor.assumeIsolated { self?.updateIcon(enabled: enabled) }
        }
        statusItem.button?.toolTip = "Faux Fan · CPU temperature & automatic cooling"
        statusItem.button?.setAccessibilityLabel("Faux Fan")
        statusMenu = StatusMenu(monitor: monitor, onHide: { [weak self] in self?.hideInterface() },
                                onSettings: { [weak self] in self?.showSettings() })
        // NSStatusItem, not a manually positioned popover, anchors the native menu.
        statusItem.menu = statusMenu.menu
        monitor.start()
    }

    private func updateIcon(enabled: Bool? = nil) {
        let state = IconState(enabled: enabled ?? monitor.enabled, lowPowerActive: monitor.lowPowerActive)
        guard state != iconState else { return }
        iconState = state
        statusItem.button?.image = StatusMenu.icon(enabled: state.enabled, lowPowerActive: state.lowPowerActive)
    }

    private func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(monitor: monitor) { [weak self] in self?.settingsWindow = nil }
        }
        // An accessory app owns no menu bar of its own; activating is what brings
        // the standard window forward and lets it take keyboard focus.
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.present()
    }

    private func hideInterface() {
        let alert = NSAlert()
        alert.messageText = "Keep Faux Fan running without the icon?"
        alert.informativeText = "The lightweight background core will keep your current cooling setting. This menu and its UI process will close. Open Faux Fan again from Finder or Spotlight to show the icon and settings. This does not add a login item."
        alert.addButton(withTitle: "Hide icon")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            if await monitor.hideInterface() {
                leavingCoreRunning = true
                NSApp.terminate(nil)
            } else {
                let error = NSAlert()
                error.messageText = "Could not detach from the core"
                error.informativeText = monitor.error ?? "Wait for the current operation to finish, then try again."
                error.runModal()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if monitor?.connected == false { monitor.start() }
        statusItem?.button?.performClick(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let monitor, !monitor.preview, !leavingCoreRunning else { return .terminateNow }
        Task {
            let wasBusy = monitor.busy
            let ready = await monitor.prepareToQuit()
            // A skipped request during reconnect is not evidence of an IPC failure.
            let decision: QuitDecision = wasBusy ? .blocked : QuitDecision.make(ready: ready, connected: monitor.connected)
            switch decision {
            case .quit:
                sender.reply(toApplicationShouldTerminate: true)
            case .blocked:
                // The core is reachable and reported why it will not stop: keep refusing.
                NSApp.activate(ignoringOtherApps: true)
                QuitAlert.blocked(error: monitor.error).runModal()
                sender.reply(toApplicationShouldTerminate: false)
            case .unreachable:
                // No IPC, so no recovery path inside this accessory app. Ask explicitly.
                NSApp.activate(ignoringOtherApps: true)
                let response = QuitAlert.unreachable(error: monitor.error).runModal()
                sender.reply(toApplicationShouldTerminate: QuitAlert.quitsAnyway(response))
            }
        }
        return .terminateLater
    }
}
