import Darwin
import Dispatch

/// Scheduler, not a second thermal policy. The actor owns the last completed
/// engine state; a serial worker temporarily owns a copy during OS I/O, so
/// blocking SMC/pmset/preferences calls never occupy Swift's cooperative
/// executor. Effects are serialized here; the SMC client additionally locks its
/// process-wide connection and cache at the OS boundary.
actor CoolingRuntime {
    private var engine: CoolingEngine
    private let worker: DispatchQueue
    private var occupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var polling: Task<Void, Never>?
    private var generation = 0
    private var handlingSignal = false

    #if CORE_TESTING
        var queuedCommands: Int { waiters.count }
    #endif

    private init(engine: CoolingEngine, worker: DispatchQueue) {
        self.engine = engine
        self.worker = worker
    }

    /// Initialization can recover an owned power transition, so callers must
    /// hold the core lock before starting a runtime.
    static func start(makeEngine: @escaping @Sendable () -> CoolingEngine) async -> CoolingRuntime {
        let worker = DispatchQueue(label: "dev.fauxfan.core.effects")
        let engine = await withCheckedContinuation { continuation in
            worker.async { continuation.resume(returning: makeEngine()) }
        }
        let runtime = CoolingRuntime(engine: engine, worker: worker)
        await runtime.schedule()
        return runtime
    }

    /// Actors are reentrant across await. This FIFO gate deliberately keeps a
    /// complete journal/read/write/verify operation atomic relative to commands.
    /// Cancellation never abandons a possibly completed privileged write. A Pause
    /// queued during Enable restores it before returning its acknowledgement.
    private func acquire() async {
        if occupied {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            occupied = true
        }
    }

    private func release() {
        if waiters.isEmpty { occupied = false } else { waiters.removeFirst().resume() }
    }

    func stopForSignal() async -> Bool {
        guard !handlingSignal else { return false }
        handlingSignal = true
        defer { handlingSignal = false }
        return await command(.stop).stopped
    }

    func command(_ request: CoreCommand?) async -> CoreSnapshot {
        // Status intentionally shows the last completed snapshot while a write
        // is in flight. Do not expose a half-applied transition as settled state.
        if request == .status { return engine.state }
        await acquire()
        defer { release() }
        guard !engine.state.stopped else { return engine.state }
        let input = engine
        engine = await withCheckedContinuation { continuation in
            worker.async {
                var updated = input
                updated.command(request)
                continuation.resume(returning: updated)
            }
        }
        schedule()
        return engine.state
    }

    private func poll(generation expected: Int) async {
        await acquire()
        defer { release() }
        // A command can replace the polling task while this tick waits for I/O.
        // A stale tick must not restart polling after Pause, Hide, or Stop.
        guard expected == generation, !engine.state.stopped else { return }
        let input = engine
        engine = await withCheckedContinuation { continuation in
            worker.async {
                var updated = input
                updated.cadence()
                if updated.state.interval > 0 { updated.sample(freshDetails: false) }
                updated.nextSample = 0
                continuation.resume(returning: updated)
            }
        }
        schedule()
    }

    private func schedule() {
        polling?.cancel()
        polling = nil
        generation += 1
        guard !engine.state.stopped else { return }
        engine.cadence()
        var delay: Double?
        if engine.state.interval > 0 {
            if engine.nextSample == 0 { engine.nextSample = engine.now + engine.state.interval }
            delay = max(0.001, engine.nextSample - engine.now)
        }
        // Even a paused core must expire a crashed UI's visible-menu lease.
        if engine.visible { delay = min(delay ?? .infinity, engine.visibleUntil - engine.now) }
        guard let delay else { return }
        let tolerance = ThermalPolicy.tolerance(interval: engine.state.interval, menuVisible: engine.visible)
        let expected = generation
        polling = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(for: .seconds(max(0.001, delay)), tolerance: .seconds(tolerance))
                guard !Task.isCancelled else { return }
                await self?.poll(generation: expected)
            } catch { /* Replaced timers terminate without producing a tick. */ }
        }
    }

    /// Requires a completed Stop. The gate drains earlier operations; the
    /// terminal state prevents later commands from reopening the connection.
    func releaseHardware() async {
        polling?.cancel()
        polling = nil
        generation += 1 // Invalidate any canceled tick already waiting on the gate.
        await acquire()
        defer { release() }
        precondition(engine.state.stopped, "Stop must succeed before releasing hardware")
        await withCheckedContinuation { continuation in
            worker.async {
                SMCAccess.close()
                continuation.resume()
            }
        }
    }
}
