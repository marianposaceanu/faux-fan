import AppKit

@main
struct MenuChecks {
    /// Window-only capture of the real native menu: the menu is popped up the way
    /// AppKit shows it, and only the menu's own window is cached into a bitmap, so
    /// nothing else on screen is recorded.
    @MainActor static func capture(_ menu: NSMenu, to file: String) {
        // The timer only ever runs on the main actor, which is where the menu is
        // tracking; the annotation is what says so in Swift 5 language mode.
        nonisolated(unsafe) let tracked = menu
        var captured = false
        let timer = Timer(timeInterval: 0.6, repeats: false) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows
                where String(describing: type(of: window)).contains("Menu") && window.isVisible {
                    guard let frame = window.contentView?.superview ?? window.contentView,
                          let representation = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
                    else { continue }
                    frame.cacheDisplay(in: frame.bounds, to: representation)
                    guard let data = representation.representation(using: .png, properties: [:]),
                          (try? data.write(to: URL(fileURLWithPath: file))) != nil
                    else { continue }
                    print("wrote \(file) from \(type(of: window)) \(window.frame.size)")
                    captured = true
                }
                tracked.cancelTracking()
            }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .default)
        NSApp.activate(ignoringOtherApps: true)
        menu.popUp(positioning: nil, at: NSPoint(x: 200, y: 600), in: nil)
        timer.invalidate()
        if !captured { print("FAIL: no native menu window was captured") }
    }

    /// Window-only capture of the status-item icon in each of its states, drawn
    /// by real `NSImageView`s from the very images the status item is given, so
    /// the template rendering and the Low Power yellow can be inspected as AppKit
    /// draws them. Nothing else on screen is recorded.
    @MainActor static func captureIcons(to file: String) {
        let states: [(String, NSImage)] = [
            ("Automation paused", StatusMenu.icon(enabled: false)),
            ("Automation enabled", StatusMenu.icon(enabled: true)),
            ("Cooling · Low Power Mode", StatusMenu.icon(enabled: true, lowPowerActive: true)),
            ("Paused · Low Power Mode", StatusMenu.icon(enabled: false, lowPowerActive: true)),
        ]
        // Each state is shown over a light and a dark backdrop in the matching
        // appearance, because a template icon takes its colour from whichever
        // menu bar it lands in.
        func well(_ image: NSImage, dark: Bool) -> NSView {
            let view = NSImageView(image: image)
            // The compact status item's own size, so clipping would show here.
            view.widthAnchor.constraint(equalToConstant: 18).isActive = true
            view.heightAnchor.constraint(equalToConstant: 18).isActive = true
            let box = NSBox()
            box.boxType = .custom
            box.borderWidth = 0
            box.cornerRadius = 4
            box.fillColor = dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.95, alpha: 1)
            box.contentViewMargins = NSSize(width: 6, height: 6)
            box.contentView = view
            box.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            return box
        }
        let rows = states.map { state -> NSView in
            let row = NSStackView(views: [well(state.1, dark: false), well(state.1, dark: true),
                                          NSTextField(labelWithString: state.0)])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 12
            return row
        }
        let content = NSStackView(views: rows)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Menu-bar icon states"
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        guard let frame = window.contentView?.superview else { return }
        frame.display()
        guard let representation = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]),
              (try? data.write(to: URL(fileURLWithPath: file))) != nil else { return }
        print("wrote \(file)")
        window.close()
    }

    @MainActor static func main() {
        _ = NSApplication.shared
        let model = Monitor(preview: true)
        model.sample = TemperatureSample(values: ["Tp01": 48, "Te05": 44])
        model.settings = PowerSettings(battery: false, charger: false)
        var hideRequests = 0
        var settingsRequests = 0
        let controller = StatusMenu(monitor: model, onHide: { hideRequests += 1 },
                                    onSettings: { settingsRequests += 1 })
        let menu = controller.menu
        if let index = CommandLine.arguments.firstIndex(of: "--screenshot"),
           CommandLine.arguments.indices.contains(index + 1) {
            NSApp.setActivationPolicy(.accessory)
            captureIcons(to: CommandLine.arguments[index + 1] + "/menu-bar-icons.png")
            capture(menu, to: CommandLine.arguments[index + 1] + "/menu.png")
            model.enabled = true
            model.policy = ThermalPolicy(settings: ThermalSettings(startCelsius: 56, recoveryCelsius: 50, minimumHoldSeconds: 60))
            capture(menu, to: CommandLine.arguments[index + 1] + "/watching.png")
            capture(menu.item(withTitle: "Cooling policy")!.submenu!, to: CommandLine.arguments[index + 1] + "/policy.png")
            model.ownsLowPower = true
            model.settings = PowerSettings(battery: true, charger: true)
            capture(menu, to: CommandLine.arguments[index + 1] + "/cooling.png")
            exit(0)
        }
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

        // Every item that does something carries a stock symbol. AppKit decorates
        // a terminate: item by itself, so without these the bottom section would
        // be the only one whose titles are indented by an image column.
        for title in ["CPU sensors", "Cooling policy", "Enable automatic cooling…",
                      "Remove permission…", "Settings…", "Show menu-bar icon"] {
            let image = menu.item(withTitle: title)?.image
            expect(image != nil, "\(title) has no image, so its title falls out of line")
            expect(image?.isTemplate == true, "\(title) must use native template rendering")
        }
        // AppKit's automatic Quit glyph varies by OS and rendering context.
        // Test our action contract, not the system's optional decoration.
        let quitItem = menu.item(withTitle: "Stop cooling & quit")
        expect(quitItem?.action == #selector(NSApplication.terminate(_:))
               && quitItem?.target === NSApplication.shared && quitItem?.keyEquivalent == "q",
               "Quit keeps the application termination flow and standard shortcut")
        expect(menu.item(withTitle: "Show menu-bar icon")?.image != nil
               && menu.item(withTitle: "Show menu-bar icon")?.state == .on,
               "the image and the checkmark stay separate columns")
        expect(StatusMenu.symbol("gearshape", "Settings") != nil,
               "the symbols must resolve on the deployment target")

        // The status item draws the same stock snowflake the automation item
        // carries, and reports a paused automation by badging that snowflake
        // with a small stock pause glyph rather than drawn artwork.
        let pausedIcon = StatusMenu.icon(enabled: false)
        let enabledIcon = StatusMenu.icon(enabled: true)
        let coolingIcon = StatusMenu.icon(enabled: true, lowPowerActive: true)
        let pausedCoolingIcon = StatusMenu.icon(enabled: false, lowPowerActive: true)
        for name in [StatusMenu.coolingSymbolName, StatusMenu.pausedBadgeSymbolName] {
            expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil,
                   "\(name) must resolve on the macOS 26 deployment target")
        }
        expect(StatusMenu.coolingSymbolName == "snowflake"
               && StatusMenu.pausedBadgeSymbolName == "pause.fill",
               "Both icon states are built from stock symbols, not drawn artwork")
        expect(enabledIcon.tiffRepresentation
               == NSImage(systemSymbolName: StatusMenu.coolingSymbolName, accessibilityDescription: nil)?
                   .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: StatusMenu.iconPointSize,
                                                                        weight: .regular))?.tiffRepresentation,
               "Enabled automation is the plain stock snowflake, unmodified")
        expect(StatusMenu.badgeDiameter < StatusMenu.iconPointSize && StatusMenu.badgeClearance > 0,
               "The pause badge stays smaller than the snowflake and keeps its own clearance")
        expect(menu.item(withTitle: "Enable automatic cooling…")?.image?.tiffRepresentation
               == StatusMenu.symbol(StatusMenu.coolingSymbolName, "Automatic cooling")?.tiffRepresentation,
               "The icon and Enable automatic cooling use one symbol")
        expect(pausedIcon.tiffRepresentation != enabledIcon.tiffRepresentation,
               "Paused and enabled automation must be told apart in the menu bar")
        expect(enabledIcon.tiffRepresentation != coolingIcon.tiffRepresentation,
               "An active Low Power Mode is distinct from plain enabled automation")
        expect(pausedIcon.accessibilityDescription?.contains("paused") == true
               && enabledIcon.accessibilityDescription?.contains("enabled") == true,
               "VoiceOver is told which state the icon shows")
        expect([pausedIcon, enabledIcon, coolingIcon, pausedCoolingIcon]
                .allSatisfy { $0.size.width <= 18 && $0.size.height <= 18 },
               "Every icon state fits the compact 18pt status item")
        expect(pausedIcon.size == enabledIcon.size,
               "Badging the snowflake must not change the status item's width")
        expect(menu.item(withTitle: "Show menu-bar icon")?.state == .on, "Visible UI exposes a checked icon setting")
        expect(menu.item(withTitle: "Stop cooling & quit")?.keyEquivalent == "q", "Quit explicitly stops the core")
        if let visibility = menu.item(withTitle: "Show menu-bar icon") {
            menu.performActionForItem(at: menu.index(of: visibility))
        }
        expect(hideRequests == 1 && !model.enabled, "Hide routes to UI lifecycle, not thermal controls")
        // The standard Settings item and its standard shortcut, opening a window
        // rather than changing anything by itself.
        let settingsItem = menu.item(withTitle: "Settings…")
        expect(settingsItem?.keyEquivalent == "," && settingsItem?.keyEquivalentModifierMask == .command,
               "Settings uses the standard Command-comma shortcut")
        if let settingsItem { menu.performActionForItem(at: menu.index(of: settingsItem)) }
        expect(settingsRequests == 1 && !model.enabled && !model.ownsLowPower,
               "Opening Settings is a UI action, not a thermal or power change")
        expect(pausedIcon.isTemplate && enabledIcon.isTemplate, "Normal mode uses native monochrome rendering")
        expect(!coolingIcon.isTemplate && !pausedCoolingIcon.isTemplate,
               "Low Power Mode preserves the yellow image color in either automation state")
        let batteryColor = StatusMenu.lowPowerColor.usingColorSpace(.sRGB)!
        expect(abs(batteryColor.redComponent - 1) < 0.001
               && abs(batteryColor.greenComponent - 219.0 / 255) < 0.001
               && abs(batteryColor.blueComponent - 78.0 / 255) < 0.001,
               "Low Power color matches the reference battery fill #FFDB4E")
        expect(pausedCoolingIcon.tiffRepresentation != coolingIcon.tiffRepresentation,
               "The pause badge stays visible while Low Power Mode is on")
        expect(pausedCoolingIcon.accessibilityDescription?.contains("paused") == true,
               "The composited paused icon keeps its VoiceOver description")
        expect(enabledIcon.size == coolingIcon.size, "Power mode changes do not change icon spacing")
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
        expect(menu.item(withTitle: "Cooling: Paused · monitoring only") != nil, "Status remains stable")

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
        expect(menu.item(withTitle: "Cooling: Active · cooling down") != nil, "Real cooling transitions remain visible")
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
        expect(policyLabels() == ["Enable: above 80°C for 6 seconds", "Fixed safeguard: at 90°C or higher, skip the wait",
                                  "Recover: below 70°C for 45 seconds", "Minimum hold: 2 minutes; up to 10 minutes on rebound"],
               "Default policy labels match the documented defaults (got \(policyLabels()))")
        model.policy = ThermalPolicy(settings: ThermalSettings(startCelsius: 86, recoveryCelsius: 64, minimumHoldSeconds: 90))
        controller.menuWillOpen(menu)
        expect(policyLabels() == ["Enable: above 86°C for 6 seconds", "Fixed safeguard: at 90°C or higher, skip the wait",
                                  "Recover: below 64°C for 45 seconds", "Minimum hold: 90 seconds; up to 10 minutes on rebound"],
               "Configured thresholds must replace the hardcoded 80/70 labels (got \(policyLabels()))")
        model.policy = ThermalPolicy(settings: ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 600))
        controller.menuWillOpen(menu)
        expect(policyLabels()[3] == "Minimum hold: 10 minutes; up to 10 minutes on rebound",
               "A 10-minute base hold must not be described by a shorter rebound cap (got \(policyLabels()[3]))")
        model.policy = ThermalPolicy(settings: ThermalSettings(startCelsius: 56, recoveryCelsius: 50, minimumHoldSeconds: 60))
        model.enabled = true
        model.ownsLowPower = false
        model.settings = PowerSettings(battery: false, charger: false)
        controller.menuWillOpen(menu)
        expect(menu.item(withTitle: "Cooling: Watching temperatures") != nil, "Enabled cooling is explicitly labelled")
        expect(policyLabels()[0] == "Enable: above 56°C for 6 seconds", "The configured start remains independent of the safeguard")
        expect(policyLabels()[3] == "Minimum hold: 1 minute; up to 10 minutes on rebound", "One minute uses the singular")
        controller.menuDidClose(menu)

        print(failures == 0 ? "Passed \(checks) native menu checks. No power settings changed." : "\(failures) native menu checks failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
