import Foundation

enum CoreClient {
    // Read-only integration fixtures supply an isolated socket. Never launch a
    // real core as a fallback when a fixture was explicitly requested.
    private static var fixtureSocket: String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--preview-core-socket"), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    static func request(_ command: CoreCommand) throws -> CoreSnapshot {
        do { return try CoreIPC.request(command, path: fixtureSocket) }
        catch let error as CoreFailure { throw PowerError.message(error.message) }
    }

    /// Asks a core that is already listening, reporting a definite absence of one
    /// — no socket, or one refused by a socket a crashed core left behind — as nil
    /// rather than as a failure. Never launches a core: saving settings must not
    /// become a way to start one. Every other outcome, including a socket that
    /// times out or answers short, stays an error, because a core may well be
    /// running and still cooling.
    static func requestIfRunning(_ command: CoreCommand) throws -> CoreSnapshot? {
        do { return try CoreIPC.request(command, path: fixtureSocket) }
        catch let error as CoreFailure {
            if error.kind == .noListener { return nil }
            throw PowerError.message(error.message)
        }
    }

    static func connect() throws -> CoreSnapshot {
        if fixtureSocket != nil { return try request(.status) }
        if let snapshot = try? request(.status) { return snapshot }
        guard let executable = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("faux-fan-core") else {
            throw PowerError.message("The bundled core executable is missing.")
        }
        let launcher = Process()
        launcher.executableURL = executable
        launcher.arguments = ["--daemon"]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
        launcher.waitUntilExit() // Only the short-lived launcher, never the detached core.
        for _ in 0..<40 {
            if let snapshot = try? request(.status) { return snapshot }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw PowerError.message("The background core could not start. Stop any older Faux Fan core before reopening an updated app.")
    }
}
