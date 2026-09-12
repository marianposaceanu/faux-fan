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
    var config = CoreConfig.Loaded(settings: .defaults, present: false, notice: "")
    var configLoads = 0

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
            },
            loadConfig: {
                self.configLoads += 1
                return self.config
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
    snapshot.settings = ThermalSettings(startCelsius: 85, recoveryCelsius: 65, minimumHoldSeconds: 300)
    snapshot.pendingHold = 90
    snapshot.configPresent = true
    snapshot.configNotice = "notice"
    let bytes = snapshot.encoded()
    expect(bytes.count == 1512, "wire size changed")
    func u64(_ offset: Int) -> UInt64 {
        bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
    expect(Array(bytes[0..<4]) == [2, 0, 0, 0], "protocol header is not little-endian version 2")
    // Protocol 2 appends; every protocol-1 offset must stay exactly where it was.
    expect(Array(bytes[4..<12]) == [1, 1, 1, 1, 1, 0, 1, 1], "flag offsets changed")
    expect(String(decoding: bytes[12..<17], as: UTF8.self) == "Model" && bytes[76] == 67, "text offsets changed")
    expect(
        Array(bytes[172..<176]) == Array("ABCD".utf8) && Array(bytes[177..<181]) == Array("WXYZ".utf8),
        "key stride changed")
    expect(Double(bitPattern: u64(272)) == 42.5 && Double(bitPattern: u64(424)) == -3.25, "value offsets changed")
    expect(
        Double(bitPattern: u64(432)) == 10 && Double(bitPattern: u64(440)) == 240 && bytes[448] == 98,
        "tail offsets changed")
    expect(
        Double(bitPattern: u64(960)) == 85 && Double(bitPattern: u64(968)) == 65
            && Double(bitPattern: u64(976)) == 300 && Double(bitPattern: u64(984)) == 90,
        "settings offsets changed")
    expect(bytes[992] == 1 && bytes[996] == 110, "settings tail offsets changed")
    let decoded = try CoreSnapshot(bytes: bytes)
    expect(
        decoded.model == snapshot.model && decoded.keys[1] == "WXYZ" && decoded.values[19] == -3.25
            && decoded.error == "boom" && decoded.settings == snapshot.settings && decoded.pendingHold == 90
            && decoded.configPresent && decoded.configNotice == "notice",
        "wire round trip failed")

    // A core speaking the old protocol must produce the upgrade instruction, not
    // a truncated decode or a silent misread of the appended settings.
    var stale = [UInt8](repeating: 0, count: 960)
    stale[0] = 1
    do {
        _ = try CoreSnapshot(bytes: stale)
        preconditionFailure("a protocol-1 record was accepted")
    } catch {
        let message = (error as? CoreFailure)?.message ?? ""
        expect(message == CoreSnapshot.mismatchMessage, "stale protocol lost its diagnostic: \(message)")
        expect(message.contains("Stop cooling & quit"), "the mismatch does not say how to upgrade safely")
    }
    expect(
        CoreSnapshot.byteCount(forVersion: 1) == 960 && CoreSnapshot.byteCount(forVersion: 2) == 1512
            && CoreSnapshot.byteCount(forVersion: 3) == nil,
        "the client cannot size an unknown protocol without a timeout")
    var short = bytes
    short.removeLast()
    do {
        _ = try CoreSnapshot(bytes: short)
        preconditionFailure("a truncated protocol-2 record was accepted")
    } catch {
        expect(
            ((error as? CoreFailure)?.message ?? "").contains("Incomplete"),
            "a truncated record must not be decoded")
    }
    expect(CoreCommand(rawValue: 7) == .reloadConfig, "the settings reload command changed its wire value")
}

private func configChecks() {
    // No file at all means the compiled defaults, and no notice.
    var fake = Fake()
    var engine = fake.engine()
    expect(
        fake.configLoads == 1 && engine.state.settings == .defaults && engine.state.configNotice.isEmpty
            && !engine.state.configPresent,
        "a missing settings file did not fall back to the compiled defaults quietly")

    // A configured core reports what it is actually running, and derives the rest.
    fake = Fake()
    let configured = ThermalSettings(startCelsius: 85, recoveryCelsius: 60, minimumHoldSeconds: 300)
    fake.config = CoreConfig.Loaded(settings: configured, present: true, notice: "")
    engine = fake.engine()
    expect(
        engine.state.settings == configured && engine.state.configPresent,
        "the snapshot did not report the effective settings")
    engine.command(.enable)
    fake.temperature = 84
    fake.now += 10
    fake.wall += 10
    engine.sample(freshDetails: false)
    expect(fake.writes.isEmpty, "84°C armed a core configured to start at 85°C")
    fake.temperature = 86
    for _ in 0..<5 {
        fake.now += 2
        fake.wall += 2
        engine.sample(freshDetails: false)
    }
    expect(engine.state.owns && fake.writes == [true], "a configured start threshold never armed")
    expect(engine.state.hold == 300, "the configured minimum hold was not used")

    // An invalid file mid-run is a notice, never a pause and never a revert.
    fake.config = CoreConfig.Loaded(settings: nil, present: true, notice: "config.json is not valid JSON")
    engine.command(.reloadConfig)
    expect(
        engine.state.settings == configured && engine.state.enabled && engine.state.owns
            && engine.state.configNotice.contains("not valid JSON"),
        "an invalid settings file discarded a known-good configuration or paused automation")
    expect(engine.state.error.isEmpty, "a settings notice was reported as a cooling failure")

    // A shorter hold must not cut the owned cycle short; it is staged and reported.
    fake.config = CoreConfig.Loaded(
        settings: ThermalSettings(startCelsius: 85, recoveryCelsius: 60, minimumHoldSeconds: 60),
        present: true, notice: "")
    engine.command(.reloadConfig)
    expect(
        engine.state.hold == 300 && engine.state.pendingHold == 60,
        "a shorter hold shortened the cooling cycle in flight instead of being staged")
    expect(engine.state.owns, "applying settings released ownership")

    // The staged hold is applied once the cycle ends, and the settings survive
    // Enable rebuilding the policy.
    fake.temperature = 55
    for _ in 0..<200 {
        fake.now += 2
        fake.wall += 2
        engine.sample(freshDetails: false)
        if !engine.state.owns { break }
    }
    expect(!engine.state.owns && fake.writes == [true, false], "the configured cycle never restored")
    engine.command(.enable)
    expect(
        engine.state.settings.minimumHoldSeconds == 60 && engine.state.settings.startCelsius == 85
            && engine.state.pendingHold == 0,
        "Enable rebuilt the policy with compiled defaults instead of the configured settings")

    // Changing a threshold discards the continuous window measured against the
    // previous one, so an old partial window cannot complete a new decision.
    fake = Fake()
    fake.config = CoreConfig.Loaded(settings: .defaults, present: true, notice: "")
    engine = fake.engine()
    engine.command(.enable)
    fake.temperature = 82
    fake.now += 1
    fake.wall += 1
    engine.sample(freshDetails: false)
    fake.now += 4
    fake.wall += 4
    engine.sample(freshDetails: false)
    fake.config = CoreConfig.Loaded(
        settings: ThermalSettings(startCelsius: 81, recoveryCelsius: 70, minimumHoldSeconds: 120),
        present: true, notice: "")
    engine.command(.reloadConfig)
    fake.now += 2
    fake.wall += 2
    engine.sample(freshDetails: false)
    expect(fake.writes.isEmpty, "samples taken under the previous threshold completed a new arming window")
    for _ in 0..<4 {
        fake.now += 2
        fake.wall += 2
        engine.sample(freshDetails: false)
    }
    expect(fake.writes == [true], "a fresh window under the new threshold never armed")

    // A start of 90°C still cools, because the immediate threshold is fixed.
    fake = Fake()
    fake.config = CoreConfig.Loaded(
        settings: ThermalSettings(startCelsius: 90, recoveryCelsius: 85, minimumHoldSeconds: 120),
        present: true, notice: "")
    engine = fake.engine()
    engine.command(.enable)
    fake.temperature = 89
    for _ in 0..<10 {
        fake.now += 2
        fake.wall += 2
        engine.sample(freshDetails: false)
    }
    expect(fake.writes.isEmpty, "89°C armed a core configured to start at 90°C")
    fake.temperature = 90
    fake.now += 2
    fake.wall += 2
    engine.sample(freshDetails: false)
    expect(fake.writes == [true], "the fixed 90°C trigger stopped working at a start threshold of 90°C")

    // An accepted reload reschedules sampling. New thresholds imply a new cadence,
    // which must not wait out a deadline the previous, slower one committed to.
    fake = Fake()
    fake.config = CoreConfig.Loaded(settings: .defaults, present: true, notice: "")
    engine = fake.engine()
    engine.nextSample = fake.now + 40
    fake.config = CoreConfig.Loaded(
        settings: ThermalSettings(startCelsius: 60, recoveryCelsius: 55, minimumHoldSeconds: 120),
        present: true, notice: "")
    engine.command(.reloadConfig)
    expect(engine.nextSample == 0, "an accepted reload kept a deadline set by the previous cadence")
    let deadline = fake.now + 40
    engine.nextSample = deadline
    fake.config = CoreConfig.Loaded(settings: nil, present: true, notice: "config.json is not valid JSON")
    engine.command(.reloadConfig)
    expect(engine.nextSample == deadline, "a rejected reload rescheduled sampling for settings it did not adopt")

    // Reloading settings never touches the ownership journal.
    fake = Fake()
    engine = fake.engine()
    let saves = fake.saves.count
    engine.command(.reloadConfig)
    expect(fake.saves.count == saves, "a settings reload wrote the ownership journal")
    expect(fake.writes.isEmpty && fake.reads.isEmpty, "a settings reload touched power settings")
}

@main
private enum EngineChecks {
    static func main() throws {
        safetyChecks()
        transitionChecks()
        configChecks()
        try wireChecks()
        print("EngineChecks: passed")
    }
}
