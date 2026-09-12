import Darwin

enum CoreCommand: UInt32 {
    case status = 1
    case visible, hidden, enable, pause, stop
    /// Re-read the settings file. Explicit, so neither the core nor the UI needs
    /// a file watcher or a polling loop for a file that changes almost never.
    case reloadConfig
}

/// In-memory Swift values are never sent directly: their layout is not a stable ABI.
struct CoreSnapshot {
    var enabled = false, owns = false, supported = false, profilesValid = false
    var battery = false, charger = false, active = false, stopped = false
    var model = "", name = "", keys: [String] = []
    var values = [Double](repeating: .nan, count: 20)
    var interval = 0.0, hold = 120.0
    var error = ""
    /// The settings the core is actually running, not what the file says. The core
    /// is the authority; the UI and CLI only display what it reports.
    var settings = ThermalSettings.defaults
    /// A configured minimum hold that has not been applied yet because it would
    /// have shortened the cooling cycle in flight. Zero when nothing is pending.
    var pendingHold = 0.0
    var configPresent = false
    var configNotice = ""

    /// Protocol 1 preserved the original arm64 C record, including padding.
    /// Protocol 2 keeps every one of those offsets and appends the effective
    /// settings, so the mismatch diagnostics below stay precise in both directions.
    static let protocolVersion: UInt32 = 2
    static let byteCount = 1512
    static func byteCount(forVersion version: UInt32) -> Int? {
        switch version {
        case 1: return 960
        case 2: return 1512
        default: return nil
        }
    }
    static let mismatchMessage =
        "Reopen a matching version of Faux Fan. Choose ‘Stop cooling & quit’ in the older app "
        + "(or run its ‘faux-fan-core stop’) before starting the updated one."

    func encoded() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.byteCount)
        func store<T>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        func text(_ value: String, at offset: Int, capacity: Int) {
            let utf8 = value.utf8.prefix(capacity - 1)
            bytes.replaceSubrange(offset..<(offset + utf8.count), with: utf8)
        }
        store(Self.protocolVersion.littleEndian, at: 0)
        for (index, flag) in [enabled, owns, supported, profilesValid, battery, charger, active, stopped].enumerated() {
            bytes[4 + index] = flag ? 1 : 0
        }
        text(model, at: 12, capacity: 64)
        text(name, at: 76, capacity: 96)
        for index in 0..<20 {
            if keys.indices.contains(index) { text(keys[index], at: 172 + index * 5, capacity: 5) }
            store(values[index].bitPattern.littleEndian, at: 272 + index * 8)
        }
        store(interval.bitPattern.littleEndian, at: 432)
        store(hold.bitPattern.littleEndian, at: 440)
        text(error, at: 448, capacity: 512)
        store(settings.startCelsius.bitPattern.littleEndian, at: 960)
        store(settings.recoveryCelsius.bitPattern.littleEndian, at: 968)
        store(settings.minimumHoldSeconds.bitPattern.littleEndian, at: 976)
        store(pendingHold.bitPattern.littleEndian, at: 984)
        bytes[992] = configPresent ? 1 : 0
        text(configNotice, at: 996, capacity: 512)
        return bytes
    }

    init() {}
    init(bytes: [UInt8]) throws {
        func number<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
            bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
        }
        func text(_ offset: Int, _ count: Int) -> String {
            String(decoding: bytes[offset..<(offset + count)].prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard bytes.count >= 4 else { throw CoreFailure("Incomplete core snapshot.") }
        guard number(0, UInt32.self) == Self.protocolVersion else { throw CoreFailure(Self.mismatchMessage) }
        guard bytes.count == Self.byteCount else { throw CoreFailure("Incomplete core snapshot.") }
        enabled = bytes[4] != 0
        owns = bytes[5] != 0
        supported = bytes[6] != 0
        profilesValid = bytes[7] != 0
        battery = bytes[8] != 0
        charger = bytes[9] != 0
        active = bytes[10] != 0
        stopped = bytes[11] != 0
        model = text(12, 64)
        name = text(76, 96)
        keys = (0..<20).map { text(172 + $0 * 5, 5) }
        values = (0..<20).map { Double(bitPattern: number(272 + $0 * 8, UInt64.self)) }
        interval = Double(bitPattern: number(432, UInt64.self))
        hold = Double(bitPattern: number(440, UInt64.self))
        error = text(448, 512)
        settings.startCelsius = Double(bitPattern: number(960, UInt64.self))
        settings.recoveryCelsius = Double(bitPattern: number(968, UInt64.self))
        settings.minimumHoldSeconds = Double(bitPattern: number(976, UInt64.self))
        pendingHold = Double(bitPattern: number(984, UInt64.self))
        configPresent = bytes[992] != 0
        configNotice = text(996, 512)
    }
}

enum CoreIPC {
    static func socketPath() throws -> String {
        var buffer = [CChar](repeating: 0, count: 104)
        let count = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard count > 0, count + "dev.fauxfan".utf8.count < buffer.count else {
            throw CoreFailure("Cannot access the private core socket directory.")
        }
        let directory = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            + "dev.fauxfan"
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else {
            throw CoreFailure("Cannot create the private core socket directory.")
        }
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else { throw CoreFailure("Unsafe core socket directory.") }
        let path = directory + "/core.sock"
        guard path.utf8.count < 104 else { throw CoreFailure("Core socket path is too long.") }
        return path
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < 104, !path.utf8.contains(0) else { throw CoreFailure("Invalid core socket path.") }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: Array(path.utf8) + [0])
        }
        return address
    }

    static func options(_ fd: Int32, receiveTimeout: Int = 30) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        var timeout = timeval(tv_sec: receiveTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        timeout.tv_sec = 30  // A transition can involve several bounded pmset calls.
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func sameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func transfer(_ fd: Int32, bytes: inout [UInt8], writing: Bool) -> Bool {
        bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let pointer = buffer.baseAddress!.advanced(by: offset)
                let count =
                    writing ? send(fd, pointer, buffer.count - offset, 0) : recv(fd, pointer, buffer.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    static let unreachableMessage =
        "Cannot connect to the Faux Fan core. Reopen the app to reconnect; power settings were not changed by the UI."

    static func request(_ command: CoreCommand, path: String? = nil) throws -> CoreSnapshot {
        var address = try address(path ?? socketPath())
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CoreFailure("Cannot open core socket.") }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        options(fd)
        var reason: Int32 = 0
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 else {
                    reason = errno
                    return false
                }
                return true
            }
        }
        guard connected else {
            // Only these two prove there is nothing on the other end: no socket
            // file at all, or one left behind by a core that is gone. Anything
            // else — a permission problem, an exhausted resource — is a failure,
            // because a core may well be running and answering the UI.
            throw CoreFailure(
                unreachableMessage, kind: reason == ENOENT || reason == ECONNREFUSED ? .noListener : .failure)
        }
        var request = withUnsafeBytes(of: command.rawValue.littleEndian) { Array($0) }
        // The length header is read first so a core speaking a different protocol
        // produces the version diagnostic instead of a receive timeout.
        var header = [UInt8](repeating: 0, count: 4)
        // A connected peer that then times out or answers short is ambiguous, so
        // it stays a plain failure: the core may still be running and cooling.
        guard sameUser(fd), transfer(fd, bytes: &request, writing: true),
            transfer(fd, bytes: &header, writing: false)
        else { throw CoreFailure(unreachableMessage) }
        let version = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard let size = CoreSnapshot.byteCount(forVersion: version) else {
            throw CoreFailure(CoreSnapshot.mismatchMessage)
        }
        var body = [UInt8](repeating: 0, count: size - 4)
        guard transfer(fd, bytes: &body, writing: false) else { throw CoreFailure(unreachableMessage) }
        return try CoreSnapshot(bytes: header + body)
    }
}
