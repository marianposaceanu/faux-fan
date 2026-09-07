import Foundation

enum CoreClient {
    // Read-only integration fixtures supply an isolated socket. Never launch a
    // real core as a fallback when a fixture was explicitly requested.
    private static var fixtureSocket: String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--preview-core-socket"), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    static func text<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }

    static func request(_ command: Int) throws -> ff_snapshot {
        var snapshot = ff_snapshot()
        var error = [CChar](repeating: 0, count: 512)
        guard ff_core_request(fixtureSocket, UInt32(command), &snapshot, &error) else {
            throw PowerError.message(String(cString: error))
        }
        return snapshot
    }

    static func connect() throws -> ff_snapshot {
        if fixtureSocket != nil { return try request(FF_STATUS) }
        if let snapshot = try? request(FF_STATUS) { return snapshot }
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
            if let snapshot = try? request(FF_STATUS) { return snapshot }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw PowerError.message("The background core could not start. Stop any older Faux Fan core before reopening an updated app.")
    }
}
