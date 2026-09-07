import Foundation

struct PowerSettings: Equatable {
    let battery: Bool
    let charger: Bool
    var bothOff: Bool { !battery && !charger }
    var bothOn: Bool { battery && charger }

    static func parse(_ preferences: [String: Any]) throws -> PowerSettings {
        var native = ff_power()
        guard ff_power_parse(preferences as CFDictionary, &native) else {
            throw PowerError.message("Could not read both power profiles. Automation is paused.")
        }
        return PowerSettings(battery: native.battery, charger: native.charger)
    }

    static func parse(_ text: String) throws -> PowerSettings {
        var native = ff_power()
        guard ff_power_parse_text(text, &native) else {
            throw PowerError.message("Could not read both power profiles. Automation is paused.")
        }
        return PowerSettings(battery: native.battery, charger: native.charger)
    }
}

enum PowerError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum PowerControl {
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard task.terminationStatus == 0 else {
            throw PowerError.message(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return text
    }

    static func settings(fresh: Bool = false) throws -> PowerSettings {
        var native = ff_power()
        var error = [CChar](repeating: 0, count: 512)
        guard ff_power_read(&native, fresh, &error) else {
            throw PowerError.message(String(cString: error))
        }
        return PowerSettings(battery: native.battery, charger: native.charger)
    }

    static var permissionPath: String { "/etc/sudoers.d/faux-fan-\(getuid())" }

    static func authorize() throws {
        // Only numeric UID and fixed commands enter this script. Never authorize an
        // app-writable executable, a shell, arbitrary pmset flags, or a wildcard.
        let rule = "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1"
        let script = """
        set -eu
        /bin/mkdir -p /etc/sudoers.d
        tmp=$(/usr/bin/mktemp /etc/sudoers.d/.faux-fan.XXXXXX)
        trap '/bin/rm -f "$tmp"' EXIT
        /usr/bin/printf '%s\\n' '\(rule)' > "$tmp"
        /usr/sbin/chown root:wheel "$tmp"
        /bin/chmod 440 "$tmp"
        /usr/sbin/visudo -cf "$tmp"
        /bin/mv -f "$tmp" '\(permissionPath)'
        """
        try administrator(script)
    }

    static func revoke() throws { try administrator("/bin/rm -f '\(permissionPath)'") }

    private static func administrator(_ shell: String) throws {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
        _ = try run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }
}
