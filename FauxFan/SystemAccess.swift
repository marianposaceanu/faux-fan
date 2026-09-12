import CoreFoundation
import Darwin
import IOKit
import os

// Shared by the UI and headless executable. Only the latter calls power writes;
// no Foundation or UI framework is required by the hardware/OS boundary.
private func cfString(_ text: String) -> CFString {
    text.withCString { CFStringCreateWithCString(kCFAllocatorDefault, $0, CFStringBuiltInEncodings.UTF8.rawValue)! }
}

private func trimASCIIWhitespace<S: StringProtocol>(_ text: S) -> String {
    String(
        text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
            .reversed().drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }).reversed())
}

struct CoreFailure: Error {
    /// Separates "nothing is listening" from "something went wrong on the way",
    /// so a caller can report a stopped core without ever reporting a timed-out
    /// or half-answered one as stopped.
    enum Kind: Sendable { case failure, noListener }

    let message: String
    let kind: Kind
    init(_ message: String, kind: Kind = .failure) {
        self.message = message
        self.kind = kind
    }
}

struct CoreHardware {
    let model: String
    let name: String
    let keys: [String]

    /// A missing fan sensor is not proof of a fanless Mac. Only known Air models
    /// get CPU keys; unknown hardware stays monitoring-only and fails closed.
    static func current() -> CoreHardware {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else {
            return CoreHardware(model: "", name: "Unsupported Mac · ", keys: [])
        }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else {
            return CoreHardware(model: "", name: "Unsupported Mac · ", keys: [])
        }
        let model = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #if arch(arm64)
            let supported: [String: (String, [String])] = [
                "MacBookAir10,1": ("MacBook Air · M1", ["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H"]),
                "Mac14,2": ("MacBook Air · M2", ["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D"]),
                "Mac14,15": ("MacBook Air · M2", ["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D"]),
                "Mac15,12": ("MacBook Air · M3", ["Te05", "Te0L", "Te0P", "Te0S", "Tp01", "Tp05", "Tp0D", "Tp0H"]),
                "Mac15,13": ("MacBook Air · M3", ["Te05", "Te0L", "Te0P", "Te0S", "Tp01", "Tp05", "Tp0D", "Tp0H"]),
                "Mac16,12": ("MacBook Air · M4", ["Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D"]),
                "Mac16,13": ("MacBook Air · M4", ["Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D"]),
                "Mac17,3": (
                    "MacBook Air · M5",
                    [
                        "Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d",
                        "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y",
                    ]
                ),
                "Mac17,4": (
                    "MacBook Air · M5",
                    [
                        "Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d",
                        "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y",
                    ]
                ),
            ]
            if let entry = supported[model] { return CoreHardware(model: model, name: entry.0, keys: entry.1) }
        #endif
        return CoreHardware(model: model, name: "Unsupported Mac · \(model)", keys: [])
    }

    func temperatures() -> [Double] {
        SMCAccess.lock.withLock { readTemperatures() }
    }

    private func readTemperatures() -> [Double] {
        var values = [Double](repeating: .nan, count: 20)
        guard !keys.isEmpty, SMCClient.open() else { return values }
        let fans = SMCClient.read("FNum")
        guard !fans.isFinite || fans <= 0 else { return values }
        var any = false
        for (index, key) in keys.prefix(20).enumerated() {
            let value = SMCClient.read(key)
            if value.isFinite && value >= 10 && value <= 125 {
                values[index] = value
                any = true
            }
        }
        if !any { SMCClient.close() }
        return values
    }
}

enum SMCAccess {
    // The entire sample, including reconnect and metadata lookup, is atomic
    // relative to close. No caller needs to assume a particular thread identity.
    fileprivate static let lock = OSAllocatedUnfairLock()
    static func close() { lock.withLock { SMCClient.close() } }
}

private enum SMCClient {
    // AppleSMC selector 2 uses an 80-byte C record. Keep it as bytes: Swift's
    // flattened layout does not preserve the tail padding in the nested C structs.
    private struct Message {
        var raw = [UInt8](repeating: 0, count: 80)

        func load<T>(_ offset: Int, as: T.Type = T.self) -> T {
            raw.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        }
        mutating func store<T>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value) { raw.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        var key: UInt32 {
            get { load(0) }
            set { store(newValue, at: 0) }
        }
        var dataSize: UInt32 {
            get { load(28) }
            set { store(newValue, at: 28) }
        }
        var dataType: UInt32 {
            get { load(32) }
            set { store(newValue, at: 32) }
        }
        var attributes: UInt8 {
            get { raw[36] }
            set { raw[36] = newValue }
        }
        var result: UInt8 {
            get { raw[40] }
            set { raw[40] = newValue }
        }
        var command: UInt8 {
            get { raw[42] }
            set { raw[42] = newValue }
        }
    }
    private struct Metadata {
        let size: UInt32
        let type: UInt32
        let attributes: UInt8
    }
    // One process-wide IOKit connection and its per-connection key metadata.
    // Every entry point holds SMCAccess.lock; the unsafe annotation is confined
    // to this manually synchronized OS boundary, not engine transfers.
    private nonisolated(unsafe) static var connection: io_connect_t = 0
    private nonisolated(unsafe) static var metadata: [UInt32: Metadata] = [:]

    static func open() -> Bool {
        if connection != 0 { return true }
        #if CORE_TESTING
            if testTransport != nil {
                connection = 1
                return true
            }
        #endif
        guard let matching = IOServiceMatching("AppleSMC") else { return false }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS
    }

    static func close() {
        if connection != 0 {
            #if CORE_TESTING
                if testTransport == nil { IOServiceClose(connection) }
            #else
                IOServiceClose(connection)
            #endif
        }
        connection = 0
        metadata.removeAll(keepingCapacity: false)
    }

    private static func code(_ string: String) -> UInt32 {
        string.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
    private static func call(_ input: inout Message, _ output: inout Message) -> Bool {
        #if CORE_TESTING
            if let transport = testTransport {
                return transport(&input.raw, &output.raw) && output.raw.count == 80 && output.result == 0
            }
        #endif
        var outputSize = 80
        let status = input.raw.withUnsafeBytes { inputBytes in
            output.raw.withUnsafeMutableBytes { outputBytes in
                IOConnectCallStructMethod(
                    connection, 2, inputBytes.baseAddress, 80,
                    outputBytes.baseAddress, &outputSize)
            }
        }
        return status == KERN_SUCCESS && outputSize == 80 && output.result == 0
    }
    static func read(_ key: String) -> Double {
        guard connection != 0, key.utf8.count == 4 else { return .nan }
        var input = Message()
        var output = Message()
        input.key = code(key)
        if let cached = metadata[input.key] {
            input.dataSize = cached.size
            input.dataType = cached.type
            input.attributes = cached.attributes
        } else {
            input.command = 9
            guard call(&input, &output), output.dataSize <= 32 else { return .nan }
            input.dataSize = output.dataSize
            input.dataType = output.dataType
            input.attributes = output.attributes
            if metadata.count < 32 {
                metadata[input.key] = Metadata(size: input.dataSize, type: input.dataType, attributes: input.attributes)
            }
        }
        input.command = 5
        guard call(&input, &output) else { return .nan }
        return output.raw.withUnsafeBytes { all in
            let raw = UnsafeRawBufferPointer(rebasing: all[48..<80])
            if input.dataType == code("flt ") && input.dataSize == 4 {
                return Double(raw.loadUnaligned(as: Float.self))
            }
            if input.dataType == code("sp78") && input.dataSize == 2 {
                return Double(Int16(bitPattern: UInt16(raw[0]) << 8 | UInt16(raw[1]))) / 256
            }
            if input.dataType == code("ui8 ") && input.dataSize == 1 { return Double(raw[0]) }
            return .nan
        }
    }

    #if CORE_TESTING
        fileprivate typealias TestTransport = (inout [UInt8], inout [UInt8]) -> Bool
        private nonisolated(unsafe) static var testTransport: TestTransport?
        fileprivate static func installTestTransport(_ transport: TestTransport?) {
            close()
            testTransport = transport
        }
    #endif
}

#if CORE_TESTING
    enum SystemAccessTest {
        static func installSMCTransport(_ transport: ((inout [UInt8], inout [UInt8]) -> Bool)?) {
            // The test callback is installed synchronously, never sent to a task.
            SMCAccess.lock.lock()
            defer { SMCAccess.lock.unlock() }
            SMCClient.installTestTransport(transport)
        }
        static func openSMC() -> Bool { SMCAccess.lock.withLock { SMCClient.open() } }
        static func closeSMC() { SMCAccess.close() }
        static func readSMC(_ key: String) -> Double { SMCAccess.lock.withLock { SMCClient.read(key) } }
    }
#endif

struct CorePower: Equatable {
    var battery: Bool
    var charger: Bool

    static func parse(text: String) -> CorePower? {
        var result = CorePower(battery: false, charger: false)
        var haveBattery = false
        var haveCharger = false
        enum Section { case none, battery, charger }
        var section = Section.none
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = trimASCIIWhitespace(raw)
            if line == "Battery Power:" {
                section = .battery
            } else if line == "AC Power:" {
                section = .charger
            } else if line.hasSuffix(":") {
                section = .none
            }
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard words.count == 2, words[0] == "lowpowermode" else { continue }
            guard words[1] == "0" || words[1] == "1" else {
                if section == .battery { haveBattery = false }
                if section == .charger { haveCharger = false }
                continue
            }
            if section == .battery {
                result.battery = words[1] == "1"
                haveBattery = true
            }
            if section == .charger {
                result.charger = words[1] == "1"
                haveCharger = true
            }
        }
        return haveBattery && haveCharger ? result : nil
    }

    static func parse(preferences: CFDictionary?) -> CorePower? {
        guard let preferences, CFGetTypeID(preferences) == CFDictionaryGetTypeID(),
            let battery = mode(preferences, "Battery Power"), let charger = mode(preferences, "AC Power")
        else { return nil }
        return CorePower(battery: battery, charger: charger)
    }

    private static func mode(_ preferences: CFDictionary, _ source: String) -> Bool? {
        let sourceKey = cfString(source)
        guard let profilePointer = CFDictionaryGetValue(preferences, Unmanaged.passUnretained(sourceKey).toOpaque())
        else { return nil }
        let profile = unsafeBitCast(profilePointer, to: CFTypeRef.self)
        guard CFGetTypeID(profile) == CFDictionaryGetTypeID() else { return nil }
        let modeKey = cfString("LowPowerMode")
        guard
            let valuePointer = CFDictionaryGetValue(
                unsafeDowncast(profile, to: CFDictionary.self), Unmanaged.passUnretained(modeKey).toOpaque())
        else { return nil }
        let value = unsafeBitCast(valuePointer, to: CFTypeRef.self)
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
        }
        guard CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        var number = 0.0
        guard CFNumberGetValue(unsafeDowncast(value, to: CFNumber.self), .doubleType, &number), number.isFinite,
            number == 0 || number == 1
        else { return nil }
        return number == 1
    }

    /// Polls prefer the lightweight SPI. Transitions force a new pmset process
    /// so cached preferences cannot cause us to overwrite a recent manual change.
    static func read(fresh: Bool = false) throws -> CorePower {
        if !fresh, let dictionary = copyPowerPreferences(), let parsed = parse(preferences: dictionary) {
            return parsed
        }
        let text = try Subprocess.run("/usr/bin/pmset", ["-g", "custom"])
        guard let parsed = parse(text: text) else {
            throw CoreFailure("Could not read both power profiles. Automation is paused.")
        }
        return parsed
    }

    /// This is the only power-write boundary. Keep the command/arguments fixed
    /// to match the account's narrow sudoers rule, then verify both profiles.
    static func set(enabled: Bool) throws {
        #if CORE_READ_ONLY || CORE_TESTING
            throw CoreFailure("Power writes are disabled in this build.")
        #else
            _ = try Subprocess.run(
                "/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "lowpowermode", enabled ? "1" : "0"])
            let actual = try read(fresh: true)
            guard enabled ? (actual.battery && actual.charger) : (!actual.battery && !actual.charger) else {
                throw CoreFailure("macOS did not apply the requested power mode.")
            }
        #endif
    }

    static func copyPowerPreferences() -> CFDictionary? {
        // The SPI is optional and returns retained. Resolving it at runtime preserves
        // launch/fallback behavior if Apple removes it and makes ownership explicit.
        typealias Function = @convention(c) () -> Unmanaged<CFDictionary>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPMCopyPMPreferences") else { return nil }
        return unsafeBitCast(symbol, to: Function.self)()?.takeRetainedValue()
    }

    var active: Bool {
        typealias CopyInfo = @convention(c) () -> Unmanaged<CFTypeRef>?
        typealias ProvidingType = @convention(c) (CFTypeRef) -> Unmanaged<CFString>?
        guard let copySymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPSCopyPowerSourcesInfo"),
            let typeSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPSGetProvidingPowerSourceType")
        else { return battery || charger }
        let copy = unsafeBitCast(copySymbol, to: CopyInfo.self)
        let providing = unsafeBitCast(typeSymbol, to: ProvidingType.self)
        guard let info = copy()?.takeRetainedValue(), let source = providing(info)?.takeUnretainedValue() else {
            return battery || charger
        }
        if CFStringCompare(source, cfString("Battery Power"), []) == .compareEqualTo { return battery }
        if CFStringCompare(source, cfString("AC Power"), []) == .compareEqualTo { return charger }
        return battery || charger
    }
}

enum Subprocess {
    static func run(
        _ path: String, _ arguments: [String], timeout: UInt64 = 8_000_000_000,
        outputLimit: Int = 65_535
    ) throws -> String {
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { throw CoreFailure(String(cString: strerror(errno))) }
        var actions: posix_spawn_file_actions_t? = nil
        var actionError = posix_spawn_file_actions_init(&actions)
        guard actionError == 0 else {
            close(descriptors[0])
            close(descriptors[1])
            throw CoreFailure(String(cString: strerror(actionError)))
        }
        if actionError == 0 { actionError = posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO) }
        if actionError == 0 { actionError = posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDERR_FILENO) }
        if actionError == 0 { actionError = posix_spawn_file_actions_addclose(&actions, descriptors[0]) }
        if actionError == 0 { actionError = posix_spawn_file_actions_addclose(&actions, descriptors[1]) }
        guard actionError == 0 else {
            posix_spawn_file_actions_destroy(&actions)
            close(descriptors[0])
            close(descriptors[1])
            throw CoreFailure(String(cString: strerror(actionError)))
        }
        var argv = ([path] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { argv.dropLast().forEach { free($0) } }
        var pid: pid_t = 0
        let spawnError = posix_spawn(&pid, path, &actions, nil, &argv, environ)
        posix_spawn_file_actions_destroy(&actions)
        close(descriptors[1])
        guard spawnError == 0 else {
            close(descriptors[0])
            throw CoreFailure(String(cString: strerror(spawnError)))
        }
        _ = fcntl(descriptors[0], F_SETFL, fcntl(descriptors[0], F_GETFL) | O_NONBLOCK)
        var output = [UInt8]()
        output.reserveCapacity(max(0, outputLimit))
        var status: Int32 = 0
        var exited = false
        var eof = false
        var timedOut = false
        let deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + timeout
        while !exited || !eof {
            var buffer = [UInt8](repeating: 0, count: 4096)
            var amount: Int = -1
            repeat {
                amount = read(descriptors[0], &buffer, buffer.count)
                if amount > 0, output.count < outputLimit {
                    output.append(contentsOf: buffer.prefix(min(amount, outputLimit - output.count)))
                }
            } while amount > 0
            if amount == 0 { eof = true }
            if !exited {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    exited = true
                } else if waited < 0 && errno != EINTR {
                    exited = true
                    status = -1
                }
            }
            if exited && eof { break }
            let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            // A descendant may inherit the pipe after the command exits. Match the
            // C implementation: drain until the deadline, then stop waiting for EOF.
            if exited && now >= deadline { break }
            if !exited && now >= deadline {
                kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                exited = true
                timedOut = true
            }
            var pollDescriptor = pollfd(fd: descriptors[0], events: Int16(POLLIN | POLLHUP), revents: 0)
            let milliseconds = exited ? 10 : Int32(min(100, deadline > now ? (deadline - now) / 1_000_000 : 0))
            _ = poll(&pollDescriptor, 1, milliseconds)
        }
        close(descriptors[0])
        let text = trimASCIIWhitespace(String(decoding: output, as: UTF8.self))
        if timedOut { throw CoreFailure("The power command timed out.") }
        // Darwin wait status stores the terminating signal in the low seven bits
        // and the normal exit code in bits 8...15 (the C macros are not imported).
        guard status != -1, status & 0x7f == 0, (status >> 8) & 0xff == 0 else {
            throw CoreFailure(text.isEmpty ? "The power command failed." : text)
        }
        return text
    }
}
