import Darwin
import Foundation

/// Settings-file and configurable-policy checks. Nothing here reads hardware,
/// writes power settings, or touches the ownership journal; the settings file
/// lives in a temporary directory supplied through the fixture-only override.
// Single-threaded fixture: no task ever runs concurrently with another here.
nonisolated(unsafe) private var checks = 0

private func expect(_ condition: Bool, _ message: String) {
    precondition(condition, message)
    checks += 1
}

private func rejects(_ json: String, containing fragment: String, _ message: String) {
    do {
        _ = try CoreConfig.decode(Data(json.utf8))
        preconditionFailure("accepted invalid settings: \(message) — \(json)")
    } catch {
        let text = (error as? CoreFailure)?.message ?? String(describing: error)
        precondition(text.contains(fragment), "\(message): expected \"\(fragment)\" in \"\(text)\"")
        checks += 1
    }
}

private func decodeChecks() throws {
    let defaults = try CoreConfig.decode(Data("{}".utf8))
    expect(defaults == .defaults, "an empty object must mean built-in defaults")
    expect(
        try CoreConfig.decode(Data(#"{"start-celsius": 78}"#.utf8))
            == ThermalSettings(startCelsius: 78, recoveryCelsius: 70, minimumHoldSeconds: 120),
        "absent keys keep their defaults")
    let full = try CoreConfig.decode(
        Data(#"{"version": 1, "start-celsius": 88, "recovery-celsius": 60, "minimum-hold-seconds": 300}"#.utf8))
    expect(
        full == ThermalSettings(startCelsius: 88, recoveryCelsius: 60, minimumHoldSeconds: 300),
        "all three settings must round trip")
    expect(
        try CoreConfig.decode(Data(#"{"start-celsius": 79.5}"#.utf8)).startCelsius == 79.5,
        "fractional degrees are accepted")

    // Types.
    rejects("[]", containing: "JSON object", "an array is not a settings object")
    rejects("not json", containing: "valid JSON", "garbage must not be guessed at")
    rejects("", containing: "valid JSON", "an empty file is not an empty object")
    rejects(#"{"start-celsius": "80"}"#, containing: "not a quoted string", "a quoted number is rejected")
    rejects(#"{"start-celsius": true}"#, containing: "not a quoted string", "a boolean must not become 1°C")
    rejects(#"{"start-celsius": null}"#, containing: "not a quoted string", "null is not a temperature")
    rejects(#"{"minimum-hold-seconds": [120]}"#, containing: "not a quoted string", "an array is not a duration")

    // Ranges. Values are rejected, never clamped.
    rejects(#"{"start-celsius": 95}"#, containing: "between 40 and 90", "above the immediate threshold")
    rejects(#"{"start-celsius": 39}"#, containing: "between 40 and 90", "below the start range")
    rejects(#"{"start-celsius": 39.9}"#, containing: "between 40 and 90", "just below the start range")
    rejects(#"{"recovery-celsius": 29}"#, containing: "between 30 and 85", "below the recovery range")
    rejects(#"{"minimum-hold-seconds": 59}"#, containing: "between 60 and 600", "below the hold range")
    rejects(#"{"minimum-hold-seconds": 601}"#, containing: "between 60 and 600", "above the hold range")
    expect(
        try CoreConfig.decode(Data(#"{"start-celsius": 90, "recovery-celsius": 85}"#.utf8)).startCelsius == 90,
        "exactly 90 is the highest accepted arming threshold")
    expect(
        try CoreConfig.decode(Data(#"{"minimum-hold-seconds": 600}"#.utf8)).minimumHoldSeconds == 600,
        "the hold bounds are inclusive")
    expect(
        try CoreConfig.decode(Data(#"{"start-celsius": 40, "recovery-celsius": 35}"#.utf8))
            == ThermalSettings(startCelsius: 40, recoveryCelsius: 35, minimumHoldSeconds: 120),
        "40°C is the lowest accepted arming threshold, with recovery five degrees below it")

    // Cross-field.
    rejects(
        #"{"start-celsius": 80, "recovery-celsius": 76}"#, containing: "at least 5°C below",
        "recovery must stay clear of arming")
    rejects(
        #"{"start-celsius": 80, "recovery-celsius": 85}"#, containing: "at least 5°C below",
        "recovery above arming would rearm immediately")
    rejects(
        #"{"start-celsius": 40, "recovery-celsius": 35.1}"#, containing: "at least 5°C below",
        "the separation still holds at the bottom of the widened start range")
    expect(
        try CoreConfig.decode(Data(#"{"start-celsius": 80, "recovery-celsius": 75}"#.utf8)).recoveryCelsius == 75,
        "exactly five degrees of separation is allowed")

    // Schema and unknown keys.
    rejects(#"{"version": 2}"#, containing: "unsupported \"version\"", "a newer schema must not be guessed at")
    rejects(#"{"start_celsius": 80}"#, containing: "unknown setting", "a near-miss key is a typo, not a new knob")
    rejects(#"{"hysteresis": 10}"#, containing: "unknown setting", "removed concepts are not silently ignored")
    rejects(#"{"a": 1, "b": 2}"#, containing: "unknown settings", "every unknown key is named")

    // Encoding is readable and round trips.
    let text = CoreConfig.encode(ThermalSettings(startCelsius: 85, recoveryCelsius: 65, minimumHoldSeconds: 90))
    expect(text.contains("\"start-celsius\" : 85"), "whole values are written without a decimal point: \(text)")
    expect(text.hasSuffix("}\n"), "the file ends with a newline")
    expect(text.contains("\n  "), "the file is pretty-printed for hand editing")
    expect(
        try CoreConfig.decode(Data(text.utf8))
            == ThermalSettings(startCelsius: 85, recoveryCelsius: 65, minimumHoldSeconds: 90),
        "encode/decode round trip")
}

private func fileChecks() throws {
    let directory = CoreConfig.directory
    let path = CoreConfig.path
    expect(path.hasSuffix("/config.json"), "the settings file is JSON at a documented path")

    let absent = CoreConfig.load()
    expect(
        !absent.present && absent.settings == .defaults && absent.notice.isEmpty,
        "a missing file means compiled defaults with no notice")

    let saved = try CoreConfig.update { $0.startCelsius = 86 }
    expect(saved.startCelsius == 86, "update returns the stored settings")
    let stored = CoreConfig.load()
    expect(
        stored.present && stored.settings?.startCelsius == 86 && stored.notice.isEmpty,
        "a written file loads back")
    expect(
        try !FileManager.default.contentsOfDirectory(atPath: directory).contains { $0.contains(".tmp") },
        "the atomic write left no temporary file behind")

    // A rejected change must leave the previous file exactly as it was.
    let before = try String(contentsOfFile: path, encoding: .utf8)
    do {
        _ = try CoreConfig.update { $0.recoveryCelsius = 84 }
        preconditionFailure("an invalid cross-field change was written")
    } catch { checks += 1 }
    expect(try String(contentsOfFile: path, encoding: .utf8) == before, "a rejected write did not modify the file")

    // An unreadable file is never silently replaced by defaults plus one edit.
    try "{ broken".write(toFile: path, atomically: true, encoding: .utf8)
    let broken = CoreConfig.load()
    expect(
        broken.present && broken.settings == nil && broken.notice.contains("valid JSON"),
        "an invalid file reports a notice and offers no settings")
    expect(broken.notice.contains("Keeping the settings already in use"), "the notice says nothing was reverted")
    do {
        _ = try CoreConfig.update { $0.startCelsius = 70 }
        preconditionFailure("an unreadable file was overwritten from defaults")
    } catch { checks += 1 }
    expect(try String(contentsOfFile: path, encoding: .utf8) == "{ broken", "the unreadable file was preserved")

    // Reset is the one operation that needs nothing from the existing file, so it
    // repairs one that cannot be decoded instead of demanding it be deleted first.
    _ = try CoreConfig.replace(.defaults)
    expect(
        CoreConfig.load().settings == .defaults && !CoreConfig.load().notice.contains("valid JSON"),
        "reset could not replace a malformed settings file")

    try FileManager.default.removeItem(atPath: path)
    _ = try CoreConfig.update { $0 = .defaults }
    expect(CoreConfig.load().settings == .defaults, "reset writes the defaults explicitly")

    // Atomic write failure: an undeletable, unwritable directory must surface an
    // error rather than a half-written file.
    let readOnly = directory + "/read-only"
    try FileManager.default.createDirectory(
        atPath: readOnly, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnly)
        try? FileManager.default.removeItem(atPath: readOnly)
    }
    do {
        try CoreConfig.withLock(exclusive: true) {
            try CoreConfig.updateTestHook(text: "{}", to: readOnly + "/config.json")
        }
        preconditionFailure("writing into an unwritable directory appeared to succeed")
    } catch { checks += 1 }
    expect(
        !FileManager.default.fileExists(atPath: readOnly + "/config.json"),
        "a failed atomic write leaves no partial file")

    // The exclusive lock is what makes two offline writers safe.
    try CoreConfig.withLock(exclusive: true) {
        expect(!CoreConfig.tryLockTestHook(exclusive: true), "a second exclusive writer must be refused")
    }
    expect(CoreConfig.tryLockTestHook(exclusive: true), "the lock is released again")
}

/// The file is read through a bounded, regular-file-only path: a settings path
/// replaced by a symlink, a FIFO, or something enormous must fail closed rather
/// than redirect the core or block the worker that polls temperatures.
private func hostileFileChecks() throws {
    let path = CoreConfig.path
    let manager = FileManager.default
    _ = try CoreConfig.replace(.defaults)

    func expectRejected(_ description: String) {
        let loaded = CoreConfig.load()
        expect(
            loaded.settings == nil && loaded.present && loaded.notice.contains("Cannot read"),
            "\(description) was read instead of rejected: \(loaded.notice)")
        expect(
            loaded.notice.contains("Keeping the settings already in use"),
            "\(description) was rejected without saying the running settings were kept")
        do {
            _ = try CoreConfig.update { $0.startCelsius = 81 }
            preconditionFailure("an edit went through \(description)")
        } catch { checks += 1 }
    }

    try manager.removeItem(atPath: path)
    let elsewhere = CoreConfig.directory + "/elsewhere.json"
    try CoreConfig.encode(.defaults).write(toFile: elsewhere, atomically: true, encoding: .utf8)
    try manager.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
    expectRejected("a symbolic link")
    try manager.removeItem(atPath: path)
    try manager.removeItem(atPath: elsewhere)

    expect(mkfifo(path, 0o600) == 0, "the fixture could not create a FIFO in place of the settings file")
    expectRejected("a FIFO")
    try manager.removeItem(atPath: path)

    try String(repeating: " ", count: 70 * 1024).write(toFile: path, atomically: true, encoding: .utf8)
    let huge = CoreConfig.load()
    expect(
        huge.settings == nil && huge.notice.contains("larger than 64 KiB"),
        "an oversized settings file was read in full: \(huge.notice)")
    try manager.removeItem(atPath: path)
}

/// A reader that cannot take the shared lock fails and keeps the settings already
/// in use. It never falls back to reading the file unlocked.
private func lockTimeoutChecks() throws {
    _ = try CoreConfig.replace(ThermalSettings(startCelsius: 83, recoveryCelsius: 70, minimumHoldSeconds: 120))
    // A second descriptor conflicts even inside one process: flock is per open
    // file description, not per process.
    let held = open(CoreConfig.directory + "/config.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    expect(held >= 0, "the fixture could not open the settings lock")
    expect(flock(held, LOCK_EX | LOCK_NB) == 0, "the fixture could not hold the settings lock")
    let blocked = CoreConfig.load()
    expect(
        blocked.settings == nil && blocked.notice.contains("holding the settings lock"),
        "a reader proceeded without the shared lock: \(blocked.notice)")
    do {
        _ = try CoreConfig.update { $0.startCelsius = 70 }
        preconditionFailure("a writer proceeded without the exclusive lock")
    } catch { checks += 1 }
    flock(held, LOCK_UN)
    close(held)
    expect(CoreConfig.load().settings?.startCelsius == 83, "the settings file was still readable afterwards")
}

/// A fixture build with no isolated directory has no settings file at all. It
/// answers with compiled defaults and refuses every write, rather than falling
/// through to the real file under Application Support.
private func failClosedChecks() throws {
    let isolated = CoreConfig.directory
    unsetenv("FF_CONFIG_DIRECTORY")
    defer { setenv("FF_CONFIG_DIRECTORY", isolated, 1) }
    expect(CoreConfig.directory.isEmpty && CoreConfig.path.isEmpty, "a fixture build invented a settings location")
    let loaded = CoreConfig.load()
    expect(
        loaded.settings == .defaults && !loaded.present && loaded.notice.isEmpty,
        "an unconfigured fixture did not answer with the compiled defaults")
    let writes: [() throws -> ThermalSettings] = [
        { try CoreConfig.update { $0.startCelsius = 81 } },
        { try CoreConfig.replace(.defaults) },
    ]
    for write in writes {
        do {
            _ = try write()
            preconditionFailure("an unconfigured fixture wrote a settings file")
        } catch {
            expect(
                ((error as? CoreFailure)?.message ?? "").contains("FF_CONFIG_DIRECTORY"),
                "the refusal did not name the override a fixture must set")
        }
    }
    do {
        try CoreConfig.withLock(exclusive: false) { preconditionFailure("an unconfigured fixture took a lock") }
    } catch { checks += 1 }
}

private func policyChecks() {
    // Defaults reproduce the shipped policy exactly.
    var policy = ThermalPolicy()
    expect(policy.settings == .defaults, "a default policy uses the documented thresholds")
    expect(policy.holdDuration == 120 && policy.settings.nearHotCelsius == 75, "derived values match the defaults")
    expect(policy.settings.maximumHoldSeconds == 600, "the default rebound cap is ten minutes")

    // A configured start of 90°C still cools: the immediate threshold is fixed.
    var hot = ThermalPolicy(settings: ThermalSettings(startCelsius: 90, recoveryCelsius: 85, minimumHoldSeconds: 120))
    expect(hot.sample(89, at: 0, ownsLowPower: false) == nil, "below a 90°C arming threshold nothing arms")
    expect(hot.sample(89, at: 20, ownsLowPower: false) == nil, "a sustained 89°C still does not arm at start 90")
    expect(hot.sample(90, at: 22, ownsLowPower: false) == .enable, "90°C must cool immediately whatever start says")
    expect(
        hot.settings.nearHotCelsius == 85,
        "near-threshold polling follows start-celsius minus five, not a constant")

    // A high base hold must not be capped below itself by the rebound cap.
    var long = ThermalPolicy(settings: ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 600))
    long.didEnable(at: 0)
    expect(long.holdDuration == 600, "the configured base hold applies to the first cycle")
    long.didDisable(at: 700)
    long.didEnable(at: 800)
    expect(long.holdDuration == 600, "a rebound never shortens a 600-second base hold")
    var short = ThermalPolicy(settings: ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 60))
    short.didEnable(at: 0)
    short.didDisable(at: 100)
    short.didEnable(at: 200)
    expect(short.holdDuration == 120, "rebound doubling still applies to a short base hold")

    // Changing thresholds discards windows measured against the old ones.
    policy = ThermalPolicy()
    expect(policy.sample(82, at: 0, ownsLowPower: false) == nil, "arming window opens at the old threshold")
    expect(policy.sample(82, at: 4, ownsLowPower: false) == nil, "still inside the debounce")
    policy.apply(ThermalSettings(startCelsius: 81, recoveryCelsius: 70, minimumHoldSeconds: 120), ownsLowPower: false)
    expect(
        policy.sample(82, at: 8, ownsLowPower: false) == nil,
        "samples taken under the previous threshold must not complete a new window")
    expect(
        policy.sample(82, at: 15, ownsLowPower: false) == .enable,
        "a fresh window under the new threshold still arms")

    // Applying a shorter hold must never cut an owned cycle short.
    policy = ThermalPolicy()
    policy.didEnable(at: 0)
    let staged = policy.apply(
        ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 60), ownsLowPower: true)
    expect(staged == 60 && policy.stagedHold == 60, "a shorter hold is staged, not applied")
    expect(policy.holdDuration == 120, "the cooling cycle in flight keeps its original minimum hold")
    for time in stride(from: 2.0, through: 118.0, by: 2) {
        expect(policy.sample(65, at: time, ownsLowPower: true) == nil, "the staged hold did not shorten the cycle")
    }
    expect(policy.sample(65, at: 120, ownsLowPower: true) == .disable, "the original hold still completes")
    policy.didDisable(at: 120)
    expect(policy.stagedHold == nil, "the staged hold clears when the cycle ends")
    policy.didEnable(at: 800)  // Well outside the rebound window.
    expect(policy.holdDuration == 60, "the next cycle starts from the newly configured hold")

    // A rebound after a change doubles the configured base, never a value the
    // previous settings produced.
    var rebound = ThermalPolicy()
    rebound.didEnable(at: 0)
    rebound.didDisable(at: 200)
    rebound.apply(
        ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 300), ownsLowPower: false)
    rebound.didEnable(at: 210)
    expect(rebound.holdDuration == 600, "the rebound chain restarts from the new base hold")

    // Lengthening while owned is safe and applies at once.
    policy = ThermalPolicy()
    policy.didEnable(at: 0)
    expect(
        policy.apply(ThermalSettings(startCelsius: 80, recoveryCelsius: 70, minimumHoldSeconds: 300), ownsLowPower: true)
            == nil && policy.holdDuration == 300,
        "a longer hold needs no staging")

    // Idle changes apply immediately.
    policy = ThermalPolicy()
    policy.apply(ThermalSettings(startCelsius: 70, recoveryCelsius: 60, minimumHoldSeconds: 240), ownsLowPower: false)
    expect(policy.holdDuration == 240 && policy.stagedHold == nil, "an idle core applies a new hold at once")
    expect(
        policy.interval(temperature: 66, ownsLowPower: false, menuVisible: false) == 2,
        "hidden near-threshold polling follows the configured start")
    expect(
        policy.interval(temperature: 64, ownsLowPower: false, menuVisible: false) == 10,
        "well below the configured threshold the core still backs off")
}

@main
private enum ConfigChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ff-config-checks-\(getpid())").path
        setenv("FF_CONFIG_DIRECTORY", directory, 1)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        precondition(
            CoreConfig.directory == directory,
            "the fixture override is required; these checks must never touch Application Support")
        try decodeChecks()
        try fileChecks()
        try hostileFileChecks()
        try lockTimeoutChecks()
        try failClosedChecks()
        policyChecks()
        print("Passed \(checks) settings-file and configurable-policy checks. No power settings changed.")
    }
}
