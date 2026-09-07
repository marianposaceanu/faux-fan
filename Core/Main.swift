import Darwin

@main
enum CoreMain {
    static func main() {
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
            let hardware: CoreHardware
            let environment: CoreEnvironment
            #if CORE_TESTING
                hardware = CoreHardware(model: "FakeModel1,1", name: "Fake CPU", keys: ["TC0P"])
                var readings = 0
                environment = CoreEnvironment(
                    temperatures: {
                        readings += 1
                        return [55 + Double(readings) * 0.1] + Array(repeating: .nan, count: 19)
                    }, readPower: { _ in CorePower(battery: false, charger: false) },
                    activePower: { $0.battery || $0.charger })
            #else
                hardware = CoreHardware.current()
                environment = CoreEnvironment(temperatures: { hardware.temperatures() })
            #endif
            defer { SMCAccess.close() }
            try CoreServer.run(path: path) {
                CoolingEngine(hardware: hardware, environment: environment, saved: OwnershipJournal.load())
            }
        } catch {
            let message = (error as? CoreFailure)?.message ?? String(describing: error)
            fputs(message + "\n", stderr)
            exit(1)
        }
    }
}
