import Darwin

#if CORE_TESTING
    /// Synthetic sampler for hardware-independent fixtures. Engine effects run
    /// only on the runtime's serial worker, so the counter needs no lock; the
    /// unchecked conformance is confined to this fixture, never production code.
    private final class FixtureSampler: @unchecked Sendable {
        private var readings = 0
        func temperatures() -> [Double] {
            readings += 1
            return [55 + Double(readings) * 0.1] + Array(repeating: .nan, count: 19)
        }
    }
#endif

@main
enum CoreMain {
    static func main() async {
        do {
            guard getuid() != 0, getuid() == geteuid() else {
                throw CoreFailure("The core must run as an unprivileged user.")
            }
            var arguments = Array(CommandLine.arguments.dropFirst())
            let daemon = arguments.last == "--daemon"
            let child = arguments.last == "--serve"
            if daemon || child { arguments.removeLast() }
            #if CORE_READ_ONLY || CORE_TESTING
                guard arguments.count == 1 else { throw CoreFailure("A fixture requires an isolated socket path.") }
                let path = arguments[0]
            #else
                guard arguments.isEmpty else { throw CoreFailure("Unknown core arguments.") }
                let path = try CoreIPC.socketPath()
            #endif
            _ = try CoreIPC.address(path)
            if daemon {
                try CoreServer.detach(arguments: arguments)
                return
            }
            if child && setsid() < 0 { throw CoreFailure("Cannot detach the core session.") }
            #if CORE_TESTING
                let hardware = CoreHardware(model: "FakeModel1,1", name: "Fake CPU", keys: ["TC0P"])
                let sampler = FixtureSampler()
                let environment = CoreEnvironment(
                    temperatures: { sampler.temperatures() },
                    readPower: { _ in CorePower(battery: false, charger: false) },
                    activePower: { $0.battery || $0.charger })
            #else
                let hardware = CoreHardware.current()
                let environment = CoreEnvironment(temperatures: { hardware.temperatures() })
            #endif
            defer { SMCAccess.close() }  // Covers failures before a runtime owns the connection.
            // The engine is built on the runtime's worker once the lock is held,
            // so saved ownership is recovered by exactly one core.
            try await CoreServer.run(path: path) {
                #if CORE_TESTING
                    if getenv("FF_TEST_SLOW_START") != nil {
                        fputs("initializing\n", stderr)
                        usleep(1_000_000)
                    }
                #endif
                return CoolingEngine(hardware: hardware, environment: environment, saved: OwnershipJournal.load())
            }
        } catch {
            let message = (error as? CoreFailure)?.message ?? String(describing: error)
            fputs(message + "\n", stderr)
            exit(1)
        }
    }
}
