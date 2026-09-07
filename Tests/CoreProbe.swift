import Darwin

/// Developer probe: requires an explicit fixture path, never defaults to the live core.
@main
enum CoreProbe {
    static func main() {
        guard CommandLine.arguments.count == 3, let raw = UInt32(CommandLine.arguments[2]),
            let command = CoreCommand(rawValue: raw)
        else { exit(1) }
        do {
            let state = try CoreIPC.request(command, path: CommandLine.arguments[1])
            print(
                "enabled=\(state.enabled) owns=\(state.owns) interval=\(state.interval) stopped=\(state.stopped) CPU=\(state.values[0]) error=\(state.error)"
            )
        } catch {
            fputs(String(describing: error) + "\n", stderr)
            exit(1)
        }
    }
}
