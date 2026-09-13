import Darwin
import Foundation

/// The command-line interface to an already-running core.
///
/// It is a client, never a second controller: every action is one of the existing
/// socket commands, so the core stays the only process that reads sensors, owns
/// the thermal policy, or runs `pmset`. `status` is strictly read-only and never
/// starts anything; only `enable` may launch the background core.
enum CoreCLI {
    private static let verbs: Set<String> = [
        "status", "enable", "pause", "stop", "config", "help", "--help", "-h", "--version", "version",
    ]

    static func handles(_ argument: String) -> Bool { verbs.contains(argument) }

    static func run(_ arguments: [String], socketPath: String, launchArguments: [String]) async -> Int32 {
        var positional: [String] = []
        var json = false
        for argument in arguments {
            if argument == "--json" { json = true } else { positional.append(argument) }
        }
        let context = Context(socket: socketPath, launch: launchArguments, json: json)
        switch positional.first {
        case "help", "--help", "-h":
            print(usageText)
            return 0
        case "--version", "version":
            print("faux-fan-core \(version) (IPC protocol \(CoreSnapshot.protocolVersion))")
            return 0
        case "status":
            guard positional.count == 1 else { return usage("status takes no arguments.") }
            return context.status()
        case "enable":
            guard positional.count == 1 else { return usage("enable takes no arguments.") }
            return context.enable()
        case "pause":
            guard positional.count == 1 else { return usage("pause takes no arguments.") }
            return context.transition(.pause)
        case "stop":
            guard positional.count == 1 else { return usage("stop takes no arguments.") }
            return context.transition(.stop)
        case "config":
            return context.config(Array(positional.dropFirst()))
        default:
            return usage("Unknown command.")
        }
    }

    static let version = "0.4.1"

    static let usageText = """
        faux-fan-core \(CoreCLI.version) — control the Faux Fan cooling core.

        USAGE
          faux-fan-core <command> [--json]

        CORE COMMANDS
          status      Report the running core's state. Read-only: it never starts
                      the core and never changes automation or power settings.
          enable      Enable automatic cooling, starting the background core if it
                      is not running yet. Cooling still begins only when the CPU
                      actually crosses the configured threshold.
          pause       Pause automation and restore Low Power Mode if, and only if,
                      Faux Fan owns the current cooling cycle. The core keeps running.
          stop        Pause and restore as above, then stop the background core.
                      A failed restore refuses to stop and reports why.

        SETTINGS COMMANDS
          config show                 Show the effective settings, the file's values,
                                      and anything waiting for the next cooling cycle.
          config set <name> <value>   Change one setting and save the file.
          config reset                Restore all three settings to their defaults.
          config reload               Tell a running core to re-read the file after
                                      you edited it by hand.
          config path                 Print the settings file path.

        SETTINGS
          start-celsius          Arm cooling above this temperature (default 80).
                                 Range \(ThermalSettings.number(ThermalSettings.startRange.lowerBound))–\(ThermalSettings.number(ThermalSettings.startRange.upperBound)).
          recovery-celsius       Restore normal power below this temperature
                                 (default 70). Range \(ThermalSettings.number(ThermalSettings.recoveryRange.lowerBound))–\(ThermalSettings.number(ThermalSettings.recoveryRange.upperBound)), and at least
                                 \(ThermalSettings.number(ThermalSettings.separation)) below start-celsius.
          minimum-hold-seconds   Shortest cooling cycle (default 120). Range
                                 \(ThermalSettings.number(ThermalSettings.holdRange.lowerBound))–\(ThermalSettings.number(ThermalSettings.holdRange.upperBound)).

          Values are rejected, not clamped. Everything else stays automatic:
          immediate cooling at \(ThermalSettings.number(ThermalSettings.immediateCelsius))°C regardless of start-celsius, the
          \(ThermalSettings.number(ThermalSettings.armingWindow))-second arming debounce, the \(ThermalSettings.number(ThermalSettings.recoveryWindow))-second continuous recovery window,
          rebound doubling, every polling cadence, and the ownership protections.
          Near-threshold polling follows start-celsius minus \(ThermalSettings.number(ThermalSettings.separation)).

          These bounds are a conservative working range, not a thermal
          certification. Normal power mode is a preference, not a replacement for
          macOS thermal protection.

        FILES
          Settings   \(CoreConfig.path)
          Writes are atomic and serialized by a lock file beside it, so an offline
          edit and a starting core cannot interleave. Settings live outside the
          app's ownership journal and permission; this file never records either.

        OTHER ARGUMENTS
          (none)      Run the core in the foreground.
          --daemon    Spawn a detached core and exit.
          --serve     Used by --daemon for the detached child.

        EXIT CODES
          0 success, including a reported ‘not running’.  1 the command failed.
          2 the command line was wrong.
        """

    private static func usage(_ text: String) -> Int32 {
        fputs("faux-fan-core: \(text)\nRun 'faux-fan-core --help'.\n", stderr)
        return 2
    }

    // MARK: - Reaching the core

    private enum Reached {
        case snapshot(CoreSnapshot)
        /// No core is listening. Not an error: the CLI reports it plainly.
        case absent
        case failed(String)
    }

    private struct Context {
        let socket: String
        let launch: [String]
        let json: Bool

        func contact(_ command: CoreCommand) -> Reached {
            guard !socket.isEmpty, access(socket, F_OK) == 0 else { return .absent }
            do { return .snapshot(try CoreIPC.request(command, path: socket)) } catch {
                guard let failure = error as? CoreFailure else { return .failed(String(describing: error)) }
                // Only a definite "nothing is listening" counts as not running. A
                // socket that is present but times out, refuses the peer check, or
                // answers short may belong to a live core that is still cooling, so
                // the command fails loudly instead of reporting it stopped.
                return failure.kind == .noListener ? .absent : .failed(failure.message)
            }
        }

        func fail(_ text: String) -> Int32 {
            if json { emit(["ok": false, "error": text]) } else { fputs("faux-fan-core: \(text)\n", stderr) }
            return 1
        }

        func emit(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                let text = String(data: data, encoding: .utf8)
            else { return }
            print(text)
        }

        // MARK: Status

        func status() -> Int32 {
            switch contact(.status) {
            case .failed(let message): return fail(message)
            case .absent:
                let file = CoreConfig.load()
                if json {
                    emit([
                        "ok": true, "running": false,
                        "settings": settingsObject(file.settings ?? .defaults),
                        "settings_source": file.settings == nil ? "unreadable" : (file.present ? "file" : "defaults"),
                        "settings_notice": file.notice,
                    ])
                } else {
                    print("Faux Fan core: not running.")
                    print("  No automation is active and no power settings are being changed.")
                    print("  Start it with 'faux-fan-core enable' or by opening the Faux Fan app.")
                    if !file.notice.isEmpty { print("  Settings notice: \(file.notice)") }
                }
                return 0
            case .snapshot(let state):
                if json {
                    emit(statusObject(state))
                } else {
                    printStatus(state)
                }
                return state.error.isEmpty ? 0 : 1
            }
        }

        private func printStatus(_ state: CoreSnapshot) {
            print("Faux Fan core: \(state.stopped ? "stopping" : "running")")
            print("  Hardware:        \(state.name) (\(state.model))\(state.supported ? "" : " — not supported")")
            print("  Automation:      \(state.enabled ? "enabled" : "paused")")
            print("  Cooling cycle:   " + (state.owns
                ? "active — Faux Fan owns Low Power Mode, minimum hold \(ThermalSettings.number(state.hold)) s"
                : "not active"))
            if state.pendingHold > 0 {
                print("                   pending minimum hold \(ThermalSettings.number(state.pendingHold)) s "
                    + "applies at the next cooling cycle")
            }
            print("  Low Power Mode:  \(state.active ? "on" : "off")"
                + (state.owns ? " (Faux Fan)" : (state.active ? " (yours — Faux Fan will not turn it off)" : "")))
            print("  Power profiles:  " + (state.profilesValid
                ? "battery \(state.battery ? "low" : "normal") · charger \(state.charger ? "low" : "normal")"
                : "unavailable"))
            let readings = zip(state.keys, state.values).filter { !$0.0.isEmpty && $0.1.isFinite }
            print("  CPU temperature: " + (readings.map(\.1).max().map {
                String(format: "%.1f °C (hottest of %d sensor%@)", $0, readings.count, readings.count == 1 ? "" : "s")
            } ?? "unavailable"))
            print("  Sampling:        " + (state.interval > 0
                ? "every \(ThermalSettings.number(state.interval)) s" : "paused until the menu opens"))
            print("  Thresholds:      start \(ThermalSettings.number(state.settings.startCelsius)) °C · "
                + "recover \(ThermalSettings.number(state.settings.recoveryCelsius)) °C · "
                + "minimum hold \(ThermalSettings.number(state.settings.minimumHoldSeconds)) s "
                + "(always immediate at \(ThermalSettings.number(ThermalSettings.immediateCelsius)) °C)")
            if !state.error.isEmpty { print("  Needs attention: \(state.error)") }
            if !state.configNotice.isEmpty { print("  Settings notice: \(state.configNotice)") }
        }

        private func statusObject(_ state: CoreSnapshot) -> [String: Any] {
            var readings: [String: Double] = [:]
            for (key, value) in zip(state.keys, state.values) where !key.isEmpty && value.isFinite {
                readings[key] = value
            }
            return [
                "ok": state.error.isEmpty, "running": true, "stopping": state.stopped,
                "model": state.model, "name": state.name, "supported": state.supported,
                "automation_enabled": state.enabled, "owns_low_power": state.owns,
                "low_power_active": state.active, "profiles_valid": state.profilesValid,
                "battery_low_power": state.battery, "charger_low_power": state.charger,
                "sample_interval_seconds": state.interval, "hold_seconds": state.hold,
                "pending_hold_seconds": state.pendingHold,
                "temperatures_celsius": readings,
                "settings": settingsObject(state.settings),
                "settings_present": state.configPresent, "settings_notice": state.configNotice,
                "error": state.error,
            ]
        }

        private func settingsObject(_ settings: ThermalSettings) -> [String: Any] {
            var object: [String: Any] = [:]
            for field in ThermalSettings.Field.allCases { object[field.rawValue] = settings[field] }
            return object
        }

        // MARK: Transitions

        func enable() -> Int32 {
            var reached = contact(.status)
            if case .absent = reached {
                do { try CoreServer.detach(arguments: launch) } catch {
                    return fail((error as? CoreFailure)?.message ?? String(describing: error))
                }
                for _ in 0..<80 {
                    reached = contact(.status)
                    if case .absent = reached { usleep(50_000) } else { break }
                }
                if case .absent = reached {
                    return fail(
                        "The background core did not start. Stop any older Faux Fan core before starting an updated one.")
                }
            }
            if case .failed(let message) = reached { return fail(message) }
            switch contact(.enable) {
            case .failed(let message): return fail(message)
            case .absent: return fail("The core stopped before it could enable automation.")
            case .snapshot(let state):
                guard state.error.isEmpty else {
                    if json { emit(statusObject(state)) } else { printStatus(state) }
                    return 1
                }
                if json {
                    emit(statusObject(state))
                } else {
                    print("Automatic cooling is enabled.")
                    print("  Cooling starts only when the CPU stays above "
                        + "\(ThermalSettings.number(state.settings.startCelsius)) °C, or immediately at "
                        + "\(ThermalSettings.number(ThermalSettings.immediateCelsius)) °C.")
                    #if !(CORE_READ_ONLY || CORE_TESTING)
                        if access("/etc/sudoers.d/faux-fan-\(getuid())", F_OK) != 0 {
                            print("  Note: the one-time administrator permission is not installed yet. Open the "
                                + "Faux Fan app and choose ‘Enable automatic cooling…’ to grant it; until then the "
                                + "first cooling transition will fail and pause automation.")
                        }
                    #endif
                }
                return 0
            }
        }

        func transition(_ command: CoreCommand) -> Int32 {
            let stopping = command == .stop
            switch contact(command) {
            case .failed(let message): return fail(message)
            case .absent:
                if json {
                    emit(["ok": true, "running": false])
                } else {
                    print("Faux Fan core: not running. Nothing to \(stopping ? "stop" : "pause"); "
                        + "no power settings were changed.")
                }
                return 0
            case .snapshot(let state):
                guard state.error.isEmpty, !stopping || state.stopped else {
                    return fail(state.error.isEmpty
                        ? "The core refused to stop and kept running so the failure stays visible."
                        : state.error)
                }
                if json {
                    emit(statusObject(state))
                } else if stopping {
                    print("Stopped. Automation is off and any Faux Fan-owned Low Power Mode was restored first.")
                } else {
                    print("Automation paused. Any Faux Fan-owned Low Power Mode was restored; the core keeps running.")
                }
                return 0
            }
        }

        // MARK: Settings

        func config(_ arguments: [String]) -> Int32 {
            // Only a fixture build started without an isolated directory: it has
            // no settings file, and must not fall back to the real one.
            guard !CoreConfig.path.isEmpty else { return fail(CoreConfig.unconfiguredMessage) }
            switch arguments.first {
            case "path":
                guard arguments.count == 1 else { return CoreCLI.usage("config path takes no arguments.") }
                if json { emit(["ok": true, "path": CoreConfig.path]) } else { print(CoreConfig.path) }
                return 0
            case "show":
                guard arguments.count == 1 else { return CoreCLI.usage("config show takes no arguments.") }
                return show()
            case "reload":
                guard arguments.count == 1 else { return CoreCLI.usage("config reload takes no arguments.") }
                switch contact(.reloadConfig) {
                case .failed(let message): return fail(message)
                case .absent:
                    if json {
                        emit(["ok": true, "running": false])
                    } else {
                        print("Faux Fan core: not running. It reads the settings file when it next starts.")
                    }
                    return 0
                case .snapshot(let state):
                    guard state.configNotice.isEmpty else { return fail(state.configNotice) }
                    return show()
                }
            case "set":
                guard arguments.count == 3 else {
                    return CoreCLI.usage("config set needs a setting name and a value.")
                }
                guard let field = ThermalSettings.Field(rawValue: arguments[1]) else {
                    return CoreCLI.usage(
                        "Unknown setting \"\(arguments[1])\". Supported: "
                            + ThermalSettings.Field.allCases.map(\.rawValue).joined(separator: ", ") + ".")
                }
                guard let value = Double(arguments[2]), value.isFinite else {
                    return CoreCLI.usage("\"\(arguments[2])\" is not a number of \(field.unit).")
                }
                // An edit reads what is stored first: a file that cannot be decoded
                // is preserved rather than replaced by defaults plus one field.
                return save { try CoreConfig.update { $0[field] = value } }
            case "reset":
                guard arguments.count == 1 else { return CoreCLI.usage("config reset takes no arguments.") }
                // Reset is the deliberate exception: it needs nothing from the
                // existing file, so it repairs one that cannot be decoded.
                return save { try CoreConfig.replace(.defaults) }
            default:
                return CoreCLI.usage("Expected: config show | set | reset | reload | path.")
            }
        }

        /// Writing never starts the core, never touches the ownership journal, and
        /// never enables automation. A running core is only asked to re-read — and
        /// saving the file is reported separately from applying it, so a save that
        /// a live core did not pick up is never presented as if it had taken effect.
        private func save(_ store: () throws -> ThermalSettings) -> Int32 {
            do { _ = try store() } catch {
                return fail((error as? CoreFailure)?.message ?? String(describing: error))
            }
            switch contact(.reloadConfig) {
            case .absent: break  // Nothing is running; the file is the whole story.
            case .failed(let message):
                return fail(
                    "Saved \(CoreConfig.path), but the running core did not apply it: \(message) "
                        + "Run 'faux-fan-core config reload' once it responds.")
            case .snapshot(let state):
                guard state.configNotice.isEmpty else {
                    return fail("Saved \(CoreConfig.path), but the running core refused it: \(state.configNotice)")
                }
            }
            return show()
        }

        private func show() -> Int32 {
            let file = CoreConfig.load()
            let reached = contact(.status)
            var running = false
            var effective = file.settings ?? .defaults
            var pendingHold = 0.0
            var notice = file.notice
            if case .snapshot(let state) = reached {
                running = true
                effective = state.settings
                pendingHold = state.pendingHold
                notice = state.configNotice
            }
            if case .failed(let message) = reached { return fail(message) }
            if json {
                var object: [String: Any] = [
                    "ok": notice.isEmpty, "path": CoreConfig.path, "file_present": file.present,
                    "running": running, "effective": settingsObject(effective),
                    "defaults": settingsObject(.defaults), "settings_notice": notice,
                ]
                object["file"] = file.settings.map { settingsObject($0) } ?? NSNull()
                if pendingHold > 0 { object["pending"] = ["minimum-hold-seconds": pendingHold] }
                emit(object)
                return notice.isEmpty ? 0 : 1
            }
            print("Settings file: \(CoreConfig.path)")
            if !file.present { print("               not created yet — built-in defaults are in use") }
            print("Core:          " + (running
                ? "running — the values below are the ones it is applying"
                : "not running — the values below come from the file"))
            print("")
            for field in ThermalSettings.Field.allCases {
                let value = effective[field]
                var note = value == ThermalSettings.defaults[field] ? "default" : "changed from \(ThermalSettings.number(ThermalSettings.defaults[field]))"
                if let stored = file.settings, stored[field] != value {
                    note = "file says \(ThermalSettings.number(stored[field])); "
                        + (field == .minimumHoldSeconds && pendingHold > 0
                            ? "applies at the next cooling cycle so the one in flight is not cut short"
                            : "run 'faux-fan-core config reload'")
                }
                let name = field.rawValue.padding(toLength: 22, withPad: " ", startingAt: 0)
                let shown = (ThermalSettings.number(value) + " " + field.unit)
                    .padding(toLength: 12, withPad: " ", startingAt: 0)
                print("  \(name)\(shown)\(note)")
            }
            print("")
            print("Fixed, not configurable: immediate cooling at "
                + "\(ThermalSettings.number(ThermalSettings.immediateCelsius)) °C, the "
                + "\(ThermalSettings.number(ThermalSettings.armingWindow))-second arming debounce,")
            print("the \(ThermalSettings.number(ThermalSettings.recoveryWindow))-second continuous recovery window, "
                + "rebound doubling, all polling cadences,")
            print("and the ownership protections. Near-threshold polling follows start-celsius minus "
                + "\(ThermalSettings.number(ThermalSettings.separation)).")
            if !notice.isEmpty {
                print("")
                print("Settings notice: \(notice)")
            }
            print("")
            print("Edit the file by hand, then run: faux-fan-core config reload")
            return notice.isEmpty ? 0 : 1
        }
    }
}
