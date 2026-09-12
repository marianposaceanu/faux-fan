import Darwin
import Foundation

/// The shared, human-readable settings file.
///
/// This is deliberately separate from the `dev.fauxfan.app` CFPreferences
/// ownership journal and from the sudoers permission: those record what the app
/// is currently doing to the system and must never be hand-edited, while this
/// file exists to be read and edited by a person. Nothing here touches either.
///
/// Format is pretty-printed JSON decoded by `JSONSerialization`, not a
/// hand-rolled parser. A single exclusive file lock — taken by `config set`,
/// `config reset`, and shared by every reader including core startup — keeps one
/// writer at a time, and every write lands through an atomic rename so a reader
/// can only ever observe a complete file.
enum CoreConfig {
    static let schemaVersion = 1
    private static let versionKey = "version"

    struct Loaded {
        /// Nil when the file exists but could not be trusted. Callers keep their
        /// last known valid settings instead of silently reverting to defaults.
        var settings: ThermalSettings?
        var present: Bool
        /// Empty unless the file needs the user's attention.
        var notice: String
    }

    // MARK: - Location

    #if CORE_READ_ONLY || CORE_TESTING
        /// A fixture build has no default location at all. Without an explicit
        /// override there is nothing to read, create, or lock, so a test can never
        /// reach — let alone modify — the real file under Application Support.
        static var directory: String { ProcessInfo.processInfo.environment["FF_CONFIG_DIRECTORY"] ?? "" }
    #else
        static var directory: String {
            let support =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            return support.appendingPathComponent("Faux Fan").path
        }
    #endif

    /// Reachable only from a fixture build that was started without an override.
    static let unconfiguredMessage =
        "This build has no settings file location. Set FF_CONFIG_DIRECTORY to an isolated directory."

    /// Empty only in that case, where reads answer with the compiled defaults and
    /// every write fails closed rather than falling back to a real location.
    static var path: String { directory.isEmpty ? "" : directory + "/config.json" }
    private static var lockPath: String { directory + "/config.lock" }

    // MARK: - Encoding

    /// Keys are the CLI argument names, so the file and `config set` share one
    /// vocabulary. Sorted output keeps hand edits producing small diffs.
    static func encode(_ settings: ThermalSettings) -> String {
        var object: [String: Any] = [versionKey: schemaVersion]
        for field in ThermalSettings.Field.allCases {
            let value = settings[field]
            object[field.rawValue] = value == value.rounded() ? Int(value) as Any : value as Any
        }
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text + "\n"
    }

    static func decode(_ data: Data) throws -> ThermalSettings {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data, options: []) } catch {
            throw CoreFailure("is not valid JSON (\(error.localizedDescription))")
        }
        guard let fields = object as? [String: Any] else {
            throw CoreFailure("must contain a JSON object, for example {\"start-celsius\": 80}")
        }
        let known = Set(ThermalSettings.Field.allCases.map(\.rawValue)).union([versionKey])
        let unknown = fields.keys.filter { !known.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw CoreFailure(
                "contains unknown setting\(unknown.count == 1 ? "" : "s") "
                    + unknown.map { "\"\($0)\"" }.joined(separator: ", ")
                    + ". Supported: " + ThermalSettings.Field.allCases.map(\.rawValue).joined(separator: ", "))
        }
        if let raw = fields[versionKey] {
            guard let version = number(raw), version == Double(schemaVersion) else {
                throw CoreFailure(
                    "has an unsupported \"version\". This build understands version \(schemaVersion).")
            }
        }
        var settings = ThermalSettings.defaults
        for field in ThermalSettings.Field.allCases {
            guard let raw = fields[field.rawValue] else { continue }  // Absent keys keep their default.
            guard let value = number(raw) else {
                throw CoreFailure("must give \"\(field.rawValue)\" as a number in \(field.unit), not a quoted string, boolean, or null")
            }
            if let problem = ThermalSettings.problem(field, value) { throw CoreFailure(problem) }
            settings[field] = value
        }
        if let problem = settings.crossFieldProblem { throw CoreFailure(problem) }
        return settings
    }

    /// `JSONSerialization` bridges `true` to an `NSNumber`, so a plain `as? Double`
    /// would quietly accept `{"start-celsius": true}` as 1°C.
    private static func number(_ raw: Any) -> Double? {
        guard CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID(), let value = raw as? Double, value.isFinite
        else { return nil }
        return value
    }

    // MARK: - Reading

    /// A settings file is a few hundred bytes. Anything larger is a mistake, and
    /// reading it into the thermal worker would be one too.
    private static let maximumBytes = 64 * 1024

    /// Bounded, regular-file-only read. `O_NOFOLLOW` refuses a symlink and
    /// `O_NONBLOCK` refuses to wait on a FIFO, so a settings path replaced by
    /// either cannot redirect the core or stall the worker that polls temperatures.
    /// Returns nil when the file simply does not exist.
    private static func read(_ file: String) throws -> Data? {
        let descriptor = open(file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw CoreFailure("it is a symbolic link, not a settings file.") }
            throw CoreFailure(String(cString: strerror(errno)) + ".")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CoreFailure(String(cString: strerror(errno)) + ".") }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw CoreFailure("it is not a regular file. Replace it with a plain JSON settings file.")
        }
        guard info.st_uid == getuid() else { throw CoreFailure("it is not owned by you.") }
        guard info.st_size <= maximumBytes else {
            throw CoreFailure("it is larger than \(maximumBytes / 1024) KiB, which no settings file needs.")
        }
        var bytes = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                if count < 0 { throw CoreFailure(String(cString: strerror(errno)) + ".") }
                break
            }
            bytes.append(contentsOf: buffer[0..<count])
            // A file growing under a reader is bounded here too, not just by fstat.
            guard bytes.count <= maximumBytes else {
                throw CoreFailure("it is larger than \(maximumBytes / 1024) KiB, which no settings file needs.")
            }
        }
        return Data(bytes)
    }

    static func load() -> Loaded {
        let file = path
        // A fixture build without an isolated directory has no file to consult.
        guard !file.isEmpty else { return Loaded(settings: .defaults, present: false, notice: "") }
        let data: Data?
        do {
            data = try withLock(exclusive: false) { try read(file) }
        } catch {
            return Loaded(
                settings: nil, present: true,
                notice: "Cannot read \(file): \(message(error)) Keeping the settings already in use.")
        }
        guard let data else { return Loaded(settings: .defaults, present: false, notice: "") }
        do { return Loaded(settings: try decode(data), present: true, notice: "") } catch {
            return Loaded(
                settings: nil, present: true,
                notice: "\(file) \(message(error)) Keeping the settings already in use; run "
                    + "'faux-fan-core config reload' after fixing the file.")
        }
    }

    // MARK: - Writing

    /// Read, modify, and write under one exclusive lock so two offline `config set`
    /// runs cannot lose each other's change, and so a core reading at startup
    /// never observes a half-written file.
    static func update(_ change: (inout ThermalSettings) throws -> Void) throws -> ThermalSettings {
        let file = path
        guard !file.isEmpty else { throw CoreFailure(unconfiguredMessage) }
        return try withLock(exclusive: true) {
            var settings = ThermalSettings.defaults
            if let data = try read(file) {
                // A file that is already unreadable must not be silently replaced
                // by defaults plus one edited field: the other fields would be
                // invented rather than preserved.
                settings = try decode(data)
            }
            try change(&settings)
            if let problem = settings.problem { throw CoreFailure(problem) }
            try writeAtomically(encode(settings), to: file)
            return settings
        }
    }

    /// An explicit reset, which is the one operation that does not need to read
    /// what is already there. It replaces the file whatever state it is in, so a
    /// malformed hand edit can be repaired without deleting the file by hand.
    static func replace(_ settings: ThermalSettings) throws -> ThermalSettings {
        let file = path
        guard !file.isEmpty else { throw CoreFailure(unconfiguredMessage) }
        if let problem = settings.problem { throw CoreFailure(problem) }
        return try withLock(exclusive: true) {
            try writeAtomically(encode(settings), to: file)
            return settings
        }
    }

    private static func writeAtomically(_ text: String, to file: String) throws {
        let template = file + ".tmpXXXXXX"
        var bytes = Array(template.utf8CString)
        let descriptor = mkstemp(&bytes)
        guard descriptor >= 0 else { throw CoreFailure(String(cString: strerror(errno))) }
        let temporary = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var written = false
        defer { if !written { unlink(temporary) } }
        do {
            guard fchmod(descriptor, 0o600) == 0 else { throw CoreFailure(String(cString: strerror(errno))) }
            let payload = Array(text.utf8)
            var offset = 0
            while offset < payload.count {
                let count = payload.withUnsafeBytes {
                    write(descriptor, $0.baseAddress!.advanced(by: offset), payload.count - offset)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CoreFailure(String(cString: strerror(errno))) }
                offset += count
            }
            // Durable before the rename, so a crash cannot leave an empty file
            // in place of valid settings.
            guard fsync(descriptor) == 0 else { throw CoreFailure(String(cString: strerror(errno))) }
            guard rename(temporary, file) == 0 else { throw CoreFailure(String(cString: strerror(errno))) }
            written = true
        } catch {
            close(descriptor)
            throw error
        }
        close(descriptor)
    }

    // MARK: - Locking

    static func withLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        guard !directory.isEmpty else { throw CoreFailure(unconfiguredMessage) }
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CoreFailure("Cannot open the settings lock: \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o077 == 0
        else { throw CoreFailure("The settings lock at \(lockPath) is not a private file owned by you.") }
        var locked = flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0
        // Writers hold this for well under a millisecond. After a full second the
        // lock is not contended, it is stuck — so this fails rather than reading
        // or writing unlocked. A reader that fails keeps the settings already in
        // use, which is the same outcome as any other unreadable file.
        for _ in 0..<100 where !locked {
            usleep(10_000)
            locked = flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0
        }
        guard locked else {
            throw CoreFailure(exclusive
                ? "Another Faux Fan process is writing the settings file."
                : "another Faux Fan process is holding the settings lock.")
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    #if CORE_TESTING
        /// Exposes the atomic write and the lock so fixtures can exercise their
        /// failure paths without reaching into the real settings location.
        static func updateTestHook(text: String, to file: String) throws { try writeAtomically(text, to: file) }
        static func tryLockTestHook(exclusive: Bool) -> Bool {
            let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            guard flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { return false }
            flock(descriptor, LOCK_UN)
            return true
        }
    #endif

    private static func message(_ error: Error) -> String {
        (error as? CoreFailure)?.message ?? error.localizedDescription
    }
}
