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
        let hidden = await monitor.hideInterface()
        precondition(hidden)
        // Reopening a UI reconnects; it must not reset the core's automation state.
        let reconnected = try CoreClient.connect()
        precondition(reconnected.enabled == monitor.enabled && reconnected.owns == monitor.ownsLowPower)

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
        let stopped = await monitor.prepareToQuit()
        precondition(stopped)
        print("CoreClientChecks: connected, sampled, hidden, recovered on menu open after IPC failure, and stopped read-only core")
    }
}
