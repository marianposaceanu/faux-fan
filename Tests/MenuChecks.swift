import AppKit

@main
struct MenuChecks {
    @MainActor static func main() {
        _ = NSApplication.shared
        let model = Monitor(preview: true)
        model.sample = TemperatureSample(values: ["Tp01": 48, "Te05": 44])
        model.settings = PowerSettings(battery: false, charger: false)
        var hideRequests = 0
        let controller = StatusMenu(monitor: model) { hideRequests += 1 }
        let menu = controller.menu
        controller.menuWillOpen(menu)
        let originalTitles = menu.items.map(\.title)
        let originalEnabled = menu.items.map(\.isEnabled)
        var failures = 0
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { print("FAIL: \(message)"); failures += 1 }
        }
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }

        let normalIcon = StatusMenu.icon(lowPowerActive: false)
        let coolingIcon = StatusMenu.icon(lowPowerActive: true)
        expect(menu.item(withTitle: "Show menu-bar icon")?.state == .on, "Visible UI exposes a checked icon setting")
        expect(menu.item(withTitle: "Stop cooling & quit")?.keyEquivalent == "q", "Quit explicitly stops the core")
        if let visibility = menu.item(withTitle: "Show menu-bar icon") {
            menu.performActionForItem(at: menu.index(of: visibility))
        }
        expect(hideRequests == 1 && !model.enabled, "Hide routes to UI lifecycle, not thermal controls")
        expect(normalIcon.isTemplate, "Normal mode uses native monochrome rendering")
        expect(!coolingIcon.isTemplate, "Low Power Mode preserves the orange image color")
        expect(normalIcon.size == coolingIcon.size, "Power mode changes do not change icon spacing")
        expect(model.menuVisible && model.nextPollInterval == 5, "Menu opening selects live cadence")
        expect(model.pollTolerance == 0.3, "Visible menu keeps a small timer tolerance")
        model.busy = true
        drain()
        expect(menu.items.map(\.title) == originalTitles, "Polling must not flash an Updating status")
        expect(menu.items.map(\.isEnabled) == originalEnabled, "Polling must not flash disabled actions")
        model.sample = TemperatureSample(values: ["Tp01": 52, "Te05": 46])
        drain()
        expect(menu.items.map(\.title) == originalTitles, "Do not publish partial poll results")
        model.busy = false
        drain()
        expect(menu.item(withTitle: "CPU temperature: 52.0°C") != nil, "Completed readings stay live")
        expect(menu.item(withTitle: "CPU average: 49.0°C") != nil, "Average updates in the same snapshot")
        expect(menu.item(withTitle: "Monitoring only") != nil, "Status remains stable")

        var changes = 0
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didChangeItemNotification, object: menu, queue: nil) { _ in changes += 1 }
        model.busy = true
        drain()
        model.sample = TemperatureSample(values: ["Tp01": 52, "Te05": 46])
        model.busy = false
        drain()
        expect(changes == 0, "An unchanged poll must not invalidate native menu items (got \(changes))")
        NotificationCenter.default.removeObserver(observer)

        model.busy = true
        model.enabled = true
        model.ownsLowPower = true
        model.settings = PowerSettings(battery: true, charger: true)
        model.busy = false
        drain()
        expect(menu.item(withTitle: "Cooling down") != nil, "Real cooling transitions remain visible")
        expect(menu.item(withTitle: "Pause automation & restore")?.state == .on, "Automation action reflects completed transition")
        controller.menuDidClose(menu)
        expect(!model.menuVisible && model.nextPollInterval == 40, "Closing menu backs off owned cooling checks")
        expect(model.pollTolerance == 4, "Slow cooling allows four seconds of wakeup coalescing")
        let closedTitles = menu.items.map(\.title)
        model.sample = TemperatureSample(values: [:])
        drain()
        expect(menu.items.map(\.title) == closedTitles, "Closed menus do no refresh work")
        controller.menuWillOpen(menu)
        expect(menu.item(withTitle: "CPU temperature: Unavailable") != nil, "Opening reads latest state")
        model.enabled = false
        model.ownsLowPower = false
        controller.menuDidClose(menu)
        expect(model.nextPollInterval == nil, "Hidden, paused monitoring does no polling")
        model.enabled = true
        model.settings = PowerSettings(battery: false, charger: false)
        model.sample = TemperatureSample(values: ["Tp01": 50])
        expect(model.nextPollInterval == 10 && model.pollTolerance == 1, "Hidden cool monitoring permits one second of coalescing")
        model.sample = TemperatureSample(values: ["Tp01": 78])
        expect(model.nextPollInterval == 2 && model.pollTolerance == 0.3, "Near-threshold checks retain tight timing")
        model.ownsLowPower = true
        model.settings = PowerSettings(battery: true, charger: true)
        model.sample = TemperatureSample(values: ["Tp01": 65])
        model.policy.didEnable(at: ProcessInfo.processInfo.systemUptime - 80)
        expect(model.nextPollInterval == 2 && model.pollTolerance == 0.3, "Continuous recovery checks retain tight timing")

        // Quit confirmation: a reachable core that refuses still blocks the quit; an
        // unreachable one offers an escape hatch that only an explicit click takes.
        expect(QuitDecision.make(ready: true, connected: true) == .quit, "A confirmed stop quits")
        expect(QuitDecision.make(ready: false, connected: true) == .blocked, "A reachable refusal keeps refusing to quit")
        expect(QuitDecision.make(ready: false, connected: false) == .unreachable, "A failed IPC offers the escape hatch")
        let blocked = QuitAlert.blocked(error: "Restore failed: pmset exited 1")
        expect(blocked.buttons.count == 1 && blocked.informativeText == "Restore failed: pmset exited 1",
               "The core's own reason is shown verbatim, with no quit-anyway option")
        let outage = QuitAlert.unreachable(error: "Cannot connect to the Faux Fan core.")
        expect(outage.buttons.map(\.title) == ["Cancel", "Quit anyway"], "Cancel precedes the destructive choice")
        expect(outage.buttons.first?.keyEquivalent == "\u{1b}", "Escape dismisses the outage alert safely")
        expect(outage.buttons.allSatisfy { $0.keyEquivalent != "\r" },
               "No keystroke may quit while the core is unreachable")
        expect(!QuitAlert.quitsAnyway(.alertFirstButtonReturn), "Cancel keeps the app running")
        expect(QuitAlert.quitsAnyway(.alertSecondButtonReturn), "Quit anyway terminates")
        expect(!QuitAlert.quitsAnyway(.alertThirdButtonReturn) && !QuitAlert.quitsAnyway(.abort),
               "Any other dismissal is treated as Cancel")
        expect(outage.informativeText.contains("Cannot connect to the Faux Fan core."),
               "The IPC failure is reported, not hidden")
        expect(outage.informativeText.contains("cannot stop the core or restore power settings"),
               "The alert must not imply a restoration happened")
        expect(outage.informativeText.contains("Low Power Mode may still be on")
               && outage.informativeText.contains("System Settings → Battery"),
               "Recovery guidance names the setting and where to change it")

        // The policy submenu must describe the settings actually in force. A
        // configured core must never be reported using the compiled defaults.
        controller.menuWillOpen(menu)
        func policyLabels() -> [String] { menu.item(withTitle: "Cooling policy")?.submenu?.items.map(\.title) ?? [] }
        expect(policyLabels() == ["Enable: above 80°C for 6 seconds", "At 90°C: enable immediately",
                                  "Recover: below 70°C for 45 seconds", "Minimum hold: 2 minutes; up to 10 minutes on rebound"],
               "Default policy labels match the documented defaults (got \(policyLabels()))")
        model.policy = ThermalPolicy(settings: ThermalSettings(startCelsius: 86, recoveryCelsius: 64, minimumHoldSeconds: 90))
        controller.menuWillOpen(menu)
        expect(policyLabels() == ["Enable: above 86°C for 6 seconds", "At 90°C: enable immediately",
                                  "Recover: below 64°C for 45 seconds", "Minimum hold: 90 seconds; up to 10 minutes on rebound"],
               "Configured thresholds must replace the hardcoded 80/70 labels (got \(policyLabels()))")
        model.policy = ThermalPolicy(settings: ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 600))
        controller.menuWillOpen(menu)
        expect(policyLabels()[3] == "Minimum hold: 10 minutes; up to 10 minutes on rebound",
               "A 10-minute base hold must not be described by a shorter rebound cap (got \(policyLabels()[3]))")
        controller.menuDidClose(menu)

        print(failures == 0 ? "Passed \(checks) native menu checks. No power settings changed." : "\(failures) native menu checks failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
