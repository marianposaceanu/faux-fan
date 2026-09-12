import AppKit

/// Opt-in adapter integration: the caller starts an isolated read-only core.
/// No production fallback is possible because CoreClient requires the fixture flag.
@main
enum CoreClientChecks {
    @MainActor static func main() async throws {
        precondition(CommandLine.arguments.contains("--preview-core-socket"))
        let monitor = Monitor()
        monitor.start()
        for _ in 0..<100 {
            if !monitor.busy { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(monitor.connected && monitor.error == nil)
        monitor.setMenuVisible(true)
        await monitor.poll()
        precondition(monitor.sample.hottest != nil && monitor.settings != nil)
        precondition(monitor.hardware.supported && monitor.menuVisible)
        precondition(monitor.pendingHold == 0, "an idle core reported a staged minimum hold")
        let hidden = await monitor.hideInterface()
        precondition(hidden)
        // Reopening a UI reconnects; it must not reset the core's automation state.
        let reconnected = try CoreClient.connect()
        precondition(reconnected.enabled == monitor.enabled && reconnected.owns == monitor.ownsLowPower)
        // The core is the authority on settings: the UI must display what it is
        // running, which here comes from the fixture's own settings file.
        precondition(
            monitor.thermalSettings == reconnected.settings,
            "the UI adapter did not adopt the core's effective settings")
        precondition(
            monitor.thermalSettings
                == ThermalSettings(startCelsius: 84, recoveryCelsius: 66, minimumHoldSeconds: 180),
            "the configured settings file did not reach the UI adapter: \(monitor.thermalSettings)")
        precondition(reconnected.configPresent && reconnected.configNotice.isEmpty)

        // Temporarily remove this fixture's socket from its advertised path.
        // The core stays alive; restoring the path simulates a transient outage
        // without launching or stopping any production process.
        monitor.setMenuVisible(false)
        let index = CommandLine.arguments.firstIndex(of: "--preview-core-socket")!
        let path = CommandLine.arguments[index + 1]
        let unavailable = path + ".offline"
        try FileManager.default.moveItem(atPath: path, toPath: unavailable)
        await monitor.poll()
        let disconnected = !monitor.connected && monitor.error != nil
        try FileManager.default.moveItem(atPath: unavailable, toPath: path)
        precondition(disconnected, "fixture outage did not disconnect the monitor")
        monitor.setMenuVisible(true)
        for _ in 0..<100 {
            if !monitor.busy { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(monitor.connected && monitor.error == nil, "opening the menu did not reconnect after IPC failure")
        precondition(monitor.enabled == reconnected.enabled && monitor.ownsLowPower == reconnected.owns)
        // A reachable core that cannot act yet must keep refusing to quit.
        monitor.busy = true
        let busyReady = await monitor.prepareToQuit()
        monitor.busy = false
        precondition(
            !busyReady && QuitDecision.make(ready: busyReady, connected: monitor.connected) == .blocked,
            "a reachable core stopped refusing the quit")

        // Quit during an outage: the fixture core is untouched and still running, so
        // the UI cannot claim a restoration and must offer the explicit escape hatch.
        monitor.setMenuVisible(false)
        try FileManager.default.moveItem(atPath: path, toPath: unavailable)
        let outageReady = await monitor.prepareToQuit()
        let outageDecision = QuitDecision.make(ready: outageReady, connected: monitor.connected)
        try FileManager.default.moveItem(atPath: unavailable, toPath: path)
        precondition(!outageReady && outageDecision == .unreachable, "an unreachable core did not offer Quit anyway")
        precondition(!QuitAlert.quitsAnyway(.alertFirstButtonReturn), "the default quit answer must be Cancel")

        monitor.setMenuVisible(true)
        for _ in 0..<100 {
            if !monitor.busy { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(monitor.connected, "the monitor did not reconnect after the quit-path outage")
        let stopped = await monitor.prepareToQuit()
        precondition(stopped && QuitDecision.make(ready: stopped, connected: monitor.connected) == .quit)
        print("CoreClientChecks: connected, sampled, hidden, recovered on menu open after IPC failure, distinguished an unreachable quit from a refused one, and stopped read-only core")
    }
}
