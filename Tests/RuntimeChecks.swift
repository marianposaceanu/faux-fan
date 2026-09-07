import Foundation

/// Only injected effects run here. Semaphores hold a fake write on its dedicated
/// worker so the test can exercise actor reentrancy without touching pmset.
/// The runtime runs every effect on one serial worker, so this double needs no
/// internal locking; the unchecked conformance stays inside the test.
private final class Effects: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    var power = CorePower(battery: false, charger: false)
    var writes: [Bool] = []
    var samples = 0

    func engine() -> CoolingEngine {
        CoolingEngine(
            hardware: CoreHardware(model: "Fake", name: "CPU", keys: ["TC0P"]),
            environment: CoreEnvironment(
                temperatures: {
                    self.samples += 1
                    return [95] + Array(repeating: .nan, count: 19)
                },
                readPower: { _ in self.power },
                writePower: { enabled in
                    if enabled {
                        self.entered.signal()
                        precondition(self.proceed.wait(timeout: .now() + 5) == .success)
                    }
                    self.writes.append(enabled)
                    self.power = CorePower(battery: enabled, charger: enabled)
                }, activePower: { $0.battery || $0.charger }, save: { _, _ in true }),
            saved: (false, false))
    }
}

@main
enum RuntimeChecks {
    static func main() async throws {
        let effects = Effects()
        let runtime = await CoolingRuntime.start { effects.engine() }
        _ = await runtime.command(.enable)
        // Opening the menu produces the next hot sample and starts the write.
        let opening = Task { await runtime.command(.visible) }
        let semaphore = effects.entered
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 3) == .success)
            }
        }
        precondition(entered, "fake enable did not start")
        let start = ContinuousClock.now
        let snapshot = await runtime.command(.status)
        precondition(start.duration(to: .now) < .seconds(1), "status blocked behind power write")
        precondition(!snapshot.owns, "status exposed an incomplete transition")
        let pause = Task { await runtime.command(.pause) }
        // Canceling a caller must not abandon its requested safety operation.
        pause.cancel()
        for _ in 0..<1_000 {
            if await runtime.queuedCommands == 1 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let queued = await runtime.queuedCommands
        precondition(queued == 1, "Pause was not queued during the blocked enable")
        effects.proceed.signal()
        _ = await opening.value
        let paused = await pause.value
        precondition(!paused.enabled && !paused.owns && effects.writes == [true, false])
        _ = await runtime.command(.hidden)
        let samples = effects.samples
        try await Task.sleep(for: .seconds(2.5))
        let idle = await runtime.command(.status)
        precondition(idle.interval == 0 && !idle.owns && effects.writes == [true, false])
        precondition(effects.samples == samples, "hidden paused runtime kept sampling")
        let stopped = await runtime.command(.stop)
        precondition(stopped.stopped)
        let afterStop = await runtime.command(.enable)
        precondition(afterStop.stopped && !afterStop.enabled)

        let failure = Effects()
        failure.power = CorePower(battery: true, charger: true)
        let owned = await CoolingRuntime.start {
            CoolingEngine(
                hardware: CoreHardware(model: "Fake", name: "CPU", keys: ["TC0P"]),
                environment: CoreEnvironment(
                    temperatures: { [75] + Array(repeating: .nan, count: 19) },
                    readPower: { _ in failure.power },
                    writePower: { _ in throw CoreFailure("simulated restore failure") },
                    activePower: { $0.battery || $0.charger }, save: { _, _ in true }),
                saved: (true, true))
        }
        let refused = await owned.stopForSignal()
        precondition(!refused, "signal discarded ownership after failed restore")
        let retained = await owned.command(.status)
        precondition(retained.owns && !retained.stopped && retained.interval == 40)
        // Shutdown closes the SMC connection on the worker that owns it and must
        // never wait behind a canceled polling task.
        await runtime.releaseHardware()
        let final = await runtime.command(.status)
        precondition(final.stopped)
        print(
            "RuntimeChecks: passed (responsive status, serialized/canceled pause, idle timer, terminal stop,"
                + " failed restore, hardware release)")
    }
}
