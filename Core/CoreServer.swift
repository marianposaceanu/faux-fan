import Darwin

enum CoreServer {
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

    static func run(path: String, makeEngine: () -> CoolingEngine) throws {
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
        let queue = kqueue()
        guard queue >= 0 else { throw CoreFailure("Cannot open event queue.") }
        defer { close(queue) }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        _ = fcntl(queue, F_SETFD, FD_CLOEXEC)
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
        var events = [
            event(UInt64(server), EVFILT_READ), event(UInt64(SIGTERM), EVFILT_SIGNAL),
            event(UInt64(SIGINT), EVFILT_SIGNAL),
        ]
        guard kevent64(queue, &events, 3, nil, 0, 0, nil) >= 0 else {
            throw CoreFailure("Cannot register core events.")
        }
        // Initialization can recover an owned power transition. It must happen
        // only AFTER winning the lock, never in a competing launcher.
        var engine = makeEngine()
        while !engine.state.stopped {
            engine.cadence()
            var delay = 0.0
            if engine.state.interval > 0 {
                if engine.nextSample == 0 { engine.nextSample = engine.now + engine.state.interval }
                delay = max(0.001, engine.nextSample - engine.now)
            }
            if engine.visible && (delay == 0 || engine.visibleUntil - engine.now < delay) {
                delay = engine.visibleUntil - engine.now
            }
            var timer = event(1, EVFILT_TIMER)
            if delay > 0 {
                timer.flags = UInt16(EV_ADD | EV_ONESHOT)
                timer.fflags = UInt32(NOTE_LEEWAY)
                timer.data = Int64(delay * 1000)
                timer.ext.1 = UInt64(
                    ThermalPolicy.tolerance(interval: engine.state.interval, menuVisible: engine.visible) * 1000)
                guard kevent64(queue, &timer, 1, nil, 0, 0, nil) >= 0 else {
                    throw CoreFailure("Cannot schedule core timer.")
                }
            } else {
                timer.flags = UInt16(EV_DELETE)
                _ = kevent64(queue, &timer, 1, nil, 0, 0, nil)
            }
            var received = kevent64_s()
            if kevent64(queue, nil, 0, &received, 1, 0, nil) < 0 {
                if errno == EINTR { continue }
                throw CoreFailure("Core event queue failed.")
            }
            switch Int32(received.filter) {
            case EVFILT_SIGNAL: engine.command(.stop)
            case EVFILT_TIMER:
                engine.cadence()
                if engine.state.interval > 0 { engine.sample(freshDetails: false) }
                engine.nextSample = 0
            case EVFILT_READ: serve(server, engine: &engine)
            default: break
            }
        }
    }

    private static func event(_ id: UInt64, _ filter: Int32) -> kevent64_s {
        var value = kevent64_s()
        value.ident = id
        value.filter = Int16(filter)
        value.flags = UInt16(EV_ADD)
        return value
    }

    private static func serve(_ server: Int32, engine: inout CoolingEngine) {
        let client = accept(server, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        CoreIPC.options(client, receiveTimeout: 1)
        var bytes = [UInt8](repeating: 0, count: 4)
        guard CoreIPC.sameUser(client), CoreIPC.transfer(client, bytes: &bytes, writing: false) else { return }
        let raw = bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        engine.command(CoreCommand(rawValue: raw))
        var response = engine.state.encoded()
        _ = CoreIPC.transfer(client, bytes: &response, writing: true)
    }
}
