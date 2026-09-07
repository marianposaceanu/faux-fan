import Darwin
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

private func code(_ text: String) -> UInt32 {
    text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

private func load<T>(_ bytes: [UInt8], _ offset: Int, as: T.Type = T.self) -> T {
    bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
}

private func store<T>(_ value: T, _ bytes: inout [UInt8], _ offset: Int) {
    withUnsafeBytes(of: value) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
}

private func testSMC() {
    var metadataCalls: [UInt32: Int] = [:]
    var readCalls: [UInt32: Int] = [:]
    var values: [UInt32: (UInt32, UInt32, UInt8, [UInt8])] = [:]
    values[code("FLT1")] = (4, code("flt "), 0xa5, Array(withUnsafeBytes(of: Float(42.25)) { $0 }))
    values[code("SP78")] = (2, code("sp78"), 3, [0xfe, 0x80])
    values[code("UI8 ")] = (1, code("ui8 "), 7, [201])
    var failTransport = false
    var failResult = false

    SystemAccessTest.installSMCTransport { input, output in
        check(input.count == 80 && output.count == 80, "SMC wire record must be exactly 80 bytes")
        let key: UInt32 = load(input, 0)
        let command = input[42]
        check(input[37] == 0 && input[38] == 0 && input[39] == 0, "nested struct tail padding was not preserved")
        check(
            input[40] == 0 && input[41] == 0 && load(input, 44, as: UInt32.self) == 0,
            "result/status/index offsets are wrong")
        if failTransport { return false }
        guard let entry = values[key] else { return false }
        if command == 9 {
            metadataCalls[key, default: 0] += 1
            store(entry.0, &output, 28)
            store(entry.1, &output, 32)
            output[36] = entry.2
        } else {
            check(command == 5, "command must be at offset 42")
            check(
                load(input, 28, as: UInt32.self) == entry.0 && load(input, 32, as: UInt32.self) == entry.1,
                "metadata fields have wrong offsets")
            check(input[36] == entry.2, "attributes must be at offset 36")
            readCalls[key, default: 0] += 1
            output.replaceSubrange(48..<(48 + entry.3.count), with: entry.3)
        }
        if failResult { output[40] = 1 }
        return true
    }
    check(SystemAccessTest.openSMC(), "fake SMC did not open")
    check(SystemAccessTest.readSMC("FLT1") == 42.25, "flt decoding failed")
    values[code("FLT1")] = (4, code("flt "), 0xa5, Array(withUnsafeBytes(of: Float(43.5)) { $0 }))
    check(SystemAccessTest.readSMC("FLT1") == 43.5, "reads must stay live")
    check(metadataCalls[code("FLT1")] == 1 && readCalls[code("FLT1")] == 2, "metadata was not cached")
    DispatchQueue.concurrentPerform(iterations: 100) { _ in
        check(SystemAccessTest.readSMC("FLT1") == 43.5, "concurrent SMC read failed")
    }
    check(readCalls[code("FLT1")] == 102 && metadataCalls[code("FLT1")] == 1, "SMC access was not serialized")
    check(SystemAccessTest.readSMC("SP78") == -1.5, "sp78 decoding failed")
    check(SystemAccessTest.readSMC("UI8 ") == 201, "ui8 decoding failed")

    failTransport = true
    check(SystemAccessTest.readSMC("FLT1").isNaN, "transport failure must return NaN")
    failTransport = false
    failResult = true
    check(SystemAccessTest.readSMC("FLT1").isNaN, "SMC result failure at offset 40 must return NaN")
    failResult = false

    SystemAccessTest.closeSMC()
    check(SystemAccessTest.openSMC(), "fake reconnect failed")
    _ = SystemAccessTest.readSMC("FLT1")
    check(metadataCalls[code("FLT1")] == 2, "reconnect must clear metadata")

    SystemAccessTest.closeSMC()
    metadataCalls.removeAll()
    values.removeAll()
    for index in 0..<33 {
        let key = String(format: "%04X", index)
        values[code(key)] = (1, code("ui8 "), 0, [UInt8(index)])
    }
    check(SystemAccessTest.openSMC(), "capacity fake did not open")
    for index in 0..<33 { _ = SystemAccessTest.readSMC(String(format: "%04X", index)) }
    _ = SystemAccessTest.readSMC("0000")
    _ = SystemAccessTest.readSMC("0020")
    check(metadataCalls[code("0000")] == 1, "cached metadata was evicted")
    check(metadataCalls[code("0020")] == 2, "metadata cache exceeded capacity 32")
    SystemAccessTest.installSMCTransport(nil)
}

private func testSubprocess() throws {
    let bounded = try Subprocess.run("/bin/sh", ["-c", "/usr/bin/yes x | /usr/bin/head -c 100000"], outputLimit: 257)
    check(bounded.utf8.count == 257, "output storage was not bounded")
    do {
        _ = try Subprocess.run("/bin/sh", ["-c", "echo expected-error >&2; exit 7"])
        fatalError("nonzero exit succeeded")
    } catch let error as CoreFailure { check(error.message == "expected-error", "nonzero output was lost") }

    do {
        _ = try Subprocess.run("/bin/sleep", ["2"], timeout: 100_000_000)
        fatalError("timeout succeeded")
    } catch let error as CoreFailure { check(error.message.contains("timed out"), "wrong timeout error") }

    let start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    _ = try Subprocess.run("/bin/sh", ["-c", "(/bin/sleep 2) & echo done"], timeout: 150_000_000)
    let elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start
    check(elapsed < 1_000_000_000, "descendant-held pipe waited for EOF")
}

@main
private enum SystemAccessChecks {
    static func main() throws {
        testSMC()
        try testSubprocess()
        do {
            try CorePower.set(enabled: false)
            fatalError("testing build allowed a power write")
        } catch let error as CoreFailure { check(error.message.contains("disabled"), "wrong read-only error") }
        print("SystemAccess checks passed")
    }
}
