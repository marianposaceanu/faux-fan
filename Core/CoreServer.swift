import Darwin
import Dispatch

/// Dispatch readiness sources bridge the Unix socket and termination signals
/// into structured concurrency. Four handlers, four buffered sockets, and one
/// waiting socket bound the retained connections; a slow or malicious local
/// client cannot create unbounded tasks or descriptors.
enum CoreServer {
    private static let socketIO = DispatchQueue(label: "dev.fauxfan.core.sockets", attributes: .concurrent)

    /// Spawn a clean image rather than forking a process with an initialized Swift runtime.
    /// The short-lived launcher exits; the session-isolated child is adopted by launchd.
    static func detach(arguments: [String]) throws {
        var actions: posix_spawn_file_actions_t?
        var result = posix_spawn_file_actions_init(&actions)
        guard result == 0 else { throw CoreFailure("Cannot initialize core launcher.") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in 0...2 where result == 0 {
            result = posix_spawn_file_actions_addopen(&actions, Int32(fd), "/dev/null", O_RDWR, 0)
        }
        guard result == 0 else { throw CoreFailure("Cannot redirect core launcher streams.") }
        var argv = ([CommandLine.arguments[0]] + arguments + ["--serve"]).map { strdup($0) } + [nil]
        defer { argv.compactMap { $0 }.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, CommandLine.arguments[0], &actions, nil, &argv, environ) == 0 else {
            throw CoreFailure("Cannot spawn the background core.")
        }
    }

    static func run(path: String, makeEngine: @escaping @Sendable () -> CoolingEngine) async throws {
        // A separate file lock survives stale-socket replacement. Never follow a
        // symlink or accept a lock writable by another user.
        let lock = open(path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CoreFailure("Cannot open core lock.") }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o077 == 0, flock(lock, LOCK_EX | LOCK_NB) == 0
        else { throw CoreFailure("Another core is running, or its lock is unsafe.") }
        umask(0o077)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { throw CoreFailure("Cannot open server socket.") }
        defer { close(server) }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        _ = fcntl(server, F_SETFL, O_NONBLOCK)
        var address = try CoreIPC.address(path)
        unlink(path)  // Only the lock holder may replace a stale socket.
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bound else { throw CoreFailure("Cannot bind core socket.") }
        defer { unlink(path) }
        guard listen(server, 4) == 0 else { throw CoreFailure("Cannot listen on core socket.") }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        // Register before initialization can block. A one-element stream retains
        // a startup signal and coalesces bursts without spawning unbounded tasks.
        let events = DispatchQueue(label: "dev.fauxfan.core.events")
        var stopContinuation: AsyncStream<Void>.Continuation!
        let stopRequests = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { stopContinuation = $0 }
        let stopChannel = stopContinuation!
        let termination = stopSource(SIGTERM, queue: events, channel: stopChannel)
        let interrupt = stopSource(SIGINT, queue: events, channel: stopChannel)

        // Initialization can recover an owned power transition. It must happen
        // only AFTER winning the lock, never in a competing launcher.
        let runtime = await CoolingRuntime.start(makeEngine: makeEngine)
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
                guard CoreIPC.sameUser(client) else {
                    close(client)
                    continue
                }
                switch channel.yield(client) {
                case .enqueued: break
                case .dropped, .terminated: close(client)
                @unknown default: close(client)
                }
            }
        }
        let shutdown = Task {
            for await _ in stopRequests {
                // A failed restore refuses to stop, so keep serving and listening.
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
                if active == 4 {
                    await group.next()
                    active -= 1
                }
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
        termination.cancel()
        interrupt.cancel()
        stopChannel.finish()
        await shutdown.value
        await runtime.releaseHardware()
    }

    /// Kept as two bindings on purpose: collecting Dispatch source existentials
    /// crashed Swift 6.3 IRGen on the deployment target this code was written
    /// for; the two bindings are kept rather than re-proving the crash is gone.
    private static func stopSource(
        _ number: Int32, queue: DispatchQueue, channel: AsyncStream<Void>.Continuation
    ) -> DispatchSourceSignal {
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler { channel.yield(()) }
        source.resume()
        return source
    }

    private static func serve(_ fd: Int32, runtime: CoolingRuntime) async -> Bool {
        defer { close(fd) }
        let raw: UInt32? = await withCheckedContinuation { continuation in
            socketIO.async {
                var bytes = [UInt8](repeating: 0, count: 4)
                let received = CoreIPC.transfer(fd, bytes: &bytes, writing: false)
                continuation.resume(
                    returning: received
                        ? bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) } : nil)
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
