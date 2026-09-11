import Foundation

private func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    precondition(value(), message)
}

/// A single-threaded double: these checks drive the engine directly with a
/// simulated clock, never through the runtime's worker.
private final class Fake: @unchecked Sendable {
    var now = 0.0, wall = 1_000.0, temperature = 55.0
    var power = CorePower(battery: false, charger: false)
    var reads: [Bool] = [], writes: [Bool] = [], saves: [(Bool, Bool)] = []
    var events: [String] = []
    var readError: CoreFailure?, writeError: CoreFailure?, saveOK = true

    func engine(saved: (Bool, Bool) = (false, false), supported: Bool = true) -> CoolingEngine {
        let environment = CoreEnvironment(
            now: { self.now }, wall: { self.wall },
            temperatures: {
                [self.temperature] + Array(repeating: .nan, count: 19)
            },
            readPower: { fresh in
                self.reads.append(fresh)
                if let error = self.readError { throw error }
                return self.power
            },
            writePower: { enabled in
                self.events.append("write:\(enabled)")
                self.writes.append(enabled)
                if let error = self.writeError { throw error }
                self.power = CorePower(battery: enabled, charger: enabled)
            }, activePower: { $0.battery || $0.charger },
            save: { enabled, owns in
                self.events.append("save:\(enabled):\(owns)")
                self.saves.append((enabled, owns))
                return self.saveOK
            })
        return CoolingEngine(
            hardware: CoreHardware(
                model: "FakeModel1,1", name: "Fake CPU",
                keys: supported ? ["TC0P"] : []), environment: environment,
            saved: (saved.0, saved.1))
    }
}

private func enable(_ engine: inout CoolingEngine, _ fake: Fake) {
    engine.command(.enable)
    fake.temperature = 90
    fake.now += 1
    fake.wall += 1
    engine.sample(freshDetails: false)
}

private func safetyChecks() {
    var fake = Fake()
    var engine = fake.engine(supported: false)
    engine.command(.enable)
    expect(!engine.state.enabled && engine.state.error.contains("Valid CPU sensors"), "unsupported hardware enabled")

    fake = Fake()
    fake.temperature = .nan
    engine = fake.engine()
    engine.command(.enable)
    expect(!engine.state.enabled && engine.state.error.contains("Valid CPU sensors"), "missing sensors enabled")

    fake = Fake()
    fake.power = CorePower(battery: true, charger: true)
    engine = fake.engine()
    engine.command(.pause)
    expect(fake.writes.isEmpty && !engine.state.owns, "user profiles were modified")

    fake = Fake()
    fake.power = CorePower(battery: true, charger: true)
    engine = fake.engine(saved: (true, true))
    fake.power = CorePower(battery: true, charger: false)
    engine.sample(freshDetails: true)
    expect(
        !engine.state.enabled && !engine.state.owns && fake.writes.isEmpty
            && engine.state.error.contains("outside Faux Fan"),
        "mixed external profile was not preserved")

    // A failed privileged write leaves ownership journaled with the setting off.
    // The next poll must reconcile that ownership without relabelling the cause.
    fake = Fake()
    engine = fake.engine()
    engine.command(.enable)
    fake.writeError = CoreFailure("sudo: a password is required")
    fake.temperature = 90
    fake.now += 1
    fake.wall += 1
    engine.sample(freshDetails: false)
    expect(
        engine.state.owns && !engine.state.enabled && !engine.state.battery && !engine.state.charger
            && engine.state.error == "sudo: a password is required",
        "failed enable write did not record its own cause")
    fake.now += 2
    fake.wall += 2
    engine.sample(freshDetails: true)
    expect(
        !engine.state.owns && !engine.state.enabled && fake.writes == [true],
        "next poll did not reconcile ownership after a failed write")
    expect(
        engine.state.error == "sudo: a password is required",
        "authorization failure was relabelled as an external change: \(engine.state.error)")

    // A genuine external change, with no pending failure, still gets its diagnostic.
    fake = Fake()
    fake.power = CorePower(battery: true, charger: true)
    engine = fake.engine(saved: (true, true))
    fake.power = CorePower(battery: false, charger: false)
    engine.sample(freshDetails: true)
    expect(
        !engine.state.owns && !engine.state.enabled && fake.writes.isEmpty
            && engine.state.error.contains("outside Faux Fan"),
        "external change lost its diagnostic")

    fake = Fake()
    fake.power = CorePower(battery: true, charger: true)
    engine = fake.engine(saved: (true, true))
    fake.writeError = CoreFailure("restore failed")
    engine.command(.stop)
    expect(
        !engine.state.stopped && engine.state.owns && !engine.state.enabled && fake.writes == [false],
        "failed restore stopped or discarded ownership")
    engine.sample(freshDetails: true)
    expect(engine.state.error == "restore failed", "successful polling erased a write failure")

    fake = Fake()
    fake.power = CorePower(battery: true, charger: true)
    engine = fake.engine(saved: (true, true))
    engine.command(.hidden)
    expect(
        engine.state.owns && engine.state.enabled && engine.state.interval == 40 && fake.writes.isEmpty,
        "hiding altered owned cooling")
    engine.command(.pause)
    expect(
        !engine.state.owns && !engine.state.enabled && !engine.state.stopped && fake.writes == [false],
        "pause failed to restore without stopping")

    fake = Fake()
    fake.power = CorePower(battery: true, charger: true)
    engine = fake.engine(saved: (true, true))
    fake.readError = CoreFailure("read failed")
    engine.command(.stop)
    expect(
        engine.state.owns && !engine.state.stopped && !engine.state.profilesValid && fake.writes.isEmpty,
        "failed fresh profile read guessed a restore")

    let leaseFake = Fake()
    leaseFake.now = 1
    var leaseEngine = leaseFake.engine()
    leaseEngine.command(.hidden)
    let reads = leaseFake.reads.count
    leaseEngine.command(.status)
    expect(leaseFake.reads.count == reads, "hidden status performed hardware reads")
    leaseEngine.command(.visible)
    expect(
        leaseFake.reads.count > reads,
        "opening visibility did not read profiles: \(leaseFake.reads), supported=\(leaseEngine.state.supported), visible=\(leaseEngine.visible)"
    )
    leaseFake.now += 9
    leaseEngine.cadence()
    expect(!leaseEngine.visible && leaseEngine.state.interval == 0, "visible lease did not expire")
}

private func transitionChecks() {
    var fake = Fake()
    var engine = fake.engine()
    engine.command(.enable)
    fake.temperature = 90
    fake.now = 1
    fake.wall += 1
    fake.reads.removeAll()
    engine.sample(freshDetails: false)
    expect(fake.reads == [true], "enable transition did not force fresh profile read")
    expect(engine.state.owns && fake.writes == [true], "hot sample did not enter full cooling")
    let saveIndex = fake.saves.firstIndex { $0.0 && $0.1 }
    expect(saveIndex != nil, "ownership was not journaled")
    expect(
        fake.events.firstIndex(of: "save:true:true")! < fake.events.firstIndex(of: "write:true")!,
        "ownership record was not durable before the power write")

    fake = Fake()
    engine = fake.engine()
    engine.command(.enable)
    fake.saveOK = false
    fake.temperature = 90
    fake.now = 1
    fake.wall += 1
    engine.sample(freshDetails: false)
    expect(
        fake.writes.isEmpty && !engine.state.enabled && engine.state.owns,
        "journal failure crossed power boundary or forgot uncertain ownership")

    fake = Fake()
    engine = fake.engine()
    enable(&engine, fake)
    fake.temperature = 65
    for _ in 0..<24 {
        fake.now += 5
        fake.wall += 5
        engine.sample(freshDetails: false)
    }
    expect(
        engine.state.enabled && !engine.state.owns && fake.writes == [true, false], "full cool cycle did not restore")
    fake.temperature = 90
    fake.now += 1
    fake.wall += 1
    engine.sample(freshDetails: false)
    engine.cadence()
    expect(engine.state.owns && engine.state.hold == 240, "rebound cycle did not lengthen hold")

    fake = Fake()
    engine = fake.engine()
    engine.command(.enable)
    fake.temperature = 85
    fake.now = 1
    fake.wall += 1
    engine.sample(freshDetails: false)
    fake.now = 5
    fake.wall += 30
    engine.sample(freshDetails: false)
    fake.now = 9
    fake.wall += 4
    engine.sample(freshDetails: false)
    expect(fake.writes.isEmpty, "wall-clock gap counted toward hot debounce")
    fake.now = 16
    fake.wall += 7
    engine.sample(freshDetails: false)
    expect(fake.writes == [true], "fresh post-gap hot window failed")
}

private func wireChecks() throws {
    var snapshot = CoreSnapshot()
    snapshot.enabled = true
    snapshot.owns = true
    snapshot.supported = true
    snapshot.profilesValid = true
    snapshot.battery = true
    snapshot.charger = false
    snapshot.active = true
    snapshot.stopped = true
    snapshot.model = "Model"
    snapshot.name = "CPU"
    snapshot.keys = ["ABCD", "WXYZ"]
    snapshot.values[0] = 42.5
    snapshot.values[19] = -3.25
    snapshot.interval = 10
    snapshot.hold = 240
    snapshot.error = "boom"
    let bytes = snapshot.encoded()
    expect(bytes.count == 960, "wire size changed")
    func u64(_ offset: Int) -> UInt64 {
        bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
    expect(Array(bytes[0..<4]) == [1, 0, 0, 0], "protocol header is not original little-endian version 1")
    expect(Array(bytes[4..<12]) == [1, 1, 1, 1, 1, 0, 1, 1], "flag offsets changed")
    expect(String(decoding: bytes[12..<17], as: UTF8.self) == "Model" && bytes[76] == 67, "text offsets changed")
    expect(
        Array(bytes[172..<176]) == Array("ABCD".utf8) && Array(bytes[177..<181]) == Array("WXYZ".utf8),
        "key stride changed")
    expect(Double(bitPattern: u64(272)) == 42.5 && Double(bitPattern: u64(424)) == -3.25, "value offsets changed")
    expect(
        Double(bitPattern: u64(432)) == 10 && Double(bitPattern: u64(440)) == 240 && bytes[448] == 98,
        "tail offsets changed")
    let decoded = try CoreSnapshot(bytes: bytes)
    expect(
        decoded.model == snapshot.model && decoded.keys[1] == "WXYZ" && decoded.values[19] == -3.25
            && decoded.error == "boom",
        "wire round trip failed")
}

@main
private enum EngineChecks {
    static func main() throws {
        safetyChecks()
        transitionChecks()
        try wireChecks()
        print("EngineChecks: passed")
    }
}
