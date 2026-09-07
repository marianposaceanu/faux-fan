import Darwin
import Dispatch

#if !CORE_TESTING && !CORE_READ_ONLY
#error("The async experiment must disable real power writes and persistence.")
#endif

/// Experimental scheduler, not a second thermal policy. The actor owns the last
/// completed engine state; a serial worker temporarily owns a copy during OS I/O.
/// Blocking SMC/pmset/preferences calls never occupy Swift's cooperative executor.
actor AsyncCoolingRuntime {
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

    static func start(makeEngine: @escaping () -> CoolingEngine) async -> AsyncCoolingRuntime {
        let worker = DispatchQueue(label: "dev.fauxfan.async-core.effects")
        let engine = await withCheckedContinuation { continuation in
            worker.async { continuation.resume(returning: makeEngine()) }
        }
        let runtime = AsyncCoolingRuntime(engine: engine, worker: worker)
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
        if waiters.isEmpty { occupied = false }
        else { waiters.removeFirst().resume() }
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
}

/// Dispatch readiness sources bridge the Unix socket/signals into structured
/// concurrency. Four handlers, four buffered sockets, and one waiting socket
/// bound the retained connections;
/// a slow or malicious local client cannot create unbounded tasks or descriptors.
enum AsyncCoreServer {
    private static let socketIO = DispatchQueue(label: "dev.fauxfan.async-core.sockets", attributes: .concurrent)

    static func run(path: String, makeEngine: @escaping () -> CoolingEngine) async throws {
        let lock = open(path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CoreFailure("Cannot open core lock.") }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw CoreFailure("Another core is running, or its lock is unsafe.")
        }
        umask(0o077)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { throw CoreFailure("Cannot open server socket.") }
        defer { close(server) }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        _ = fcntl(server, F_SETFL, O_NONBLOCK)
        var address = try CoreIPC.address(path)
        unlink(path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bound else { throw CoreFailure("Cannot bind core socket.") }
        defer { unlink(path) }
        guard listen(server, 4) == 0 else { throw CoreFailure("Cannot listen on core socket.") }
        signal(SIGPIPE, SIG_IGN); signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)

        // Register before initialization can block. A one-element stream retains
        // a startup signal and coalesces bursts without spawning unbounded tasks.
        let events = DispatchQueue(label: "dev.fauxfan.async-core.events")
        var stopContinuation: AsyncStream<Void>.Continuation!
        let stopRequests = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { stopContinuation = $0 }
        let stopChannel = stopContinuation!
        let signals = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: number, queue: events)
            source.setEventHandler { stopChannel.yield(()) }
            source.resume()
            return source
        }

        // No ownership recovery or power access occurs before the lock is held.
        let runtime = await AsyncCoolingRuntime.start(makeEngine: makeEngine)
        var continuation: AsyncStream<Int32>.Continuation!
        let connections = AsyncStream<Int32>(bufferingPolicy: .bufferingOldest(4)) { continuation = $0 }
        let channel = continuation!
        let readable = DispatchSource.makeReadSource(fileDescriptor: server, queue: events)
        readable.setEventHandler {
            while true {
                let client = accept(server, nil, nil)
                if client < 0 { break }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                // Darwin can inherit O_NONBLOCK from the listening socket.
                _ = fcntl(client, F_SETFL, 0)
                CoreIPC.options(client, receiveTimeout: 1)
                guard CoreIPC.sameUser(client) else { close(client); continue }
                switch channel.yield(client) {
                case .enqueued: break
                case .dropped, .terminated: close(client)
                @unknown default: close(client)
                }
            }
        }
        let shutdown = Task {
            for await _ in stopRequests {
                if await runtime.stopForSignal() {
                    channel.finish()
                    return
                }
            }
        }
        readable.resume()
        await withTaskGroup(of: Void.self) { group in
            var active = 0
            for await client in connections {
                if active == 4 { await group.next(); active -= 1 }
                active += 1
                group.addTask {
                    let stopped = await serve(client, runtime: runtime)
                    if stopped { channel.finish() }
                }
            }
            // Finish drains buffered sockets and joins handlers. Never cancel a
            // write in progress or close a descriptor while its worker uses it.
            await group.waitForAll()
        }
        // Wait for readiness callbacks to stop before closing/reusing the fd.
        await withCheckedContinuation { finished in
            readable.setCancelHandler { finished.resume() }
            readable.cancel()
        }
        for source in signals { source.cancel() }
        stopChannel.finish()
        await shutdown.value
    }

    private static func serve(_ fd: Int32, runtime: AsyncCoolingRuntime) async -> Bool {
        defer { close(fd) }
        let raw: UInt32? = await withCheckedContinuation { continuation in
            socketIO.async {
                var bytes = [UInt8](repeating: 0, count: 4)
                let received = CoreIPC.transfer(fd, bytes: &bytes, writing: false)
                continuation.resume(returning: received ? bytes.withUnsafeBytes {
                    UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
                } : nil)
            }
        }
        guard let raw else { return false }
        let snapshot = await runtime.command(CoreCommand(rawValue: raw))
        await withCheckedContinuation { continuation in
            socketIO.async {
                var bytes = snapshot.encoded()
                _ = CoreIPC.transfer(fd, bytes: &bytes, writing: true)
                continuation.resume()
            }
        }
        return snapshot.stopped
    }
}

#if ASYNC_CORE_EXECUTABLE
@main
enum AsyncCoreMain {
    static func main() async {
        do {
            guard getuid() != 0, getuid() == geteuid() else { throw CoreFailure("Unprivileged user required.") }
            var arguments = Array(CommandLine.arguments.dropFirst())
            let daemon = arguments.last == "--daemon", child = arguments.last == "--serve"
            if daemon || child { arguments.removeLast() }
            // This experiment cannot use the production socket or preference domain.
            guard arguments.count == 1 else { throw CoreFailure("An isolated fixture socket is required.") }
            let path = arguments[0]
            _ = try CoreIPC.address(path)
            if daemon { try CoreServer.detach(arguments: arguments); return }
            if child && setsid() < 0 { throw CoreFailure("Cannot detach core session.") }
            defer { SMCAccess.close() }
            try await AsyncCoreServer.run(path: path) {
                let hardware: CoreHardware
                let environment: CoreEnvironment
                #if CORE_TESTING
                if getenv("FF_TEST_SLOW_START") != nil {
                    fputs("initializing\n", stderr)
                    usleep(1_000_000)
                }
                hardware = CoreHardware(model: "FakeModel1,1", name: "Fake CPU", keys: ["TC0P"])
                var readings = 0
                environment = CoreEnvironment(temperatures: {
                    readings += 1
                    return [55 + Double(readings) * 0.1] + Array(repeating: .nan, count: 19)
                }, readPower: { _ in CorePower(battery: false, charger: false) }, activePower: { $0.battery || $0.charger })
                #else
                hardware = CoreHardware.current()
                environment = CoreEnvironment(temperatures: { hardware.temperatures() })
                #endif
                return CoolingEngine(hardware: hardware, environment: environment, saved: (false, false))
            }
        } catch {
            fputs(String(describing: error) + "\n", stderr)
            exit(1)
        }
    }
}
#endif
