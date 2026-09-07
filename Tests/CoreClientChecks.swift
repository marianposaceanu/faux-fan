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
        let stopped = await monitor.prepareToQuit()
        precondition(stopped)
        print("CoreClientChecks: connected, sampled, hidden, reconnected, and stopped read-only core")
    }
}
