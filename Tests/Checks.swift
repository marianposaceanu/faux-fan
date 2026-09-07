import Foundation

@main
struct Checks {
    static func main() throws {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            checks += 1
        }
        var policy = ThermalPolicy()
        expect(policy.sample(80, at: 0, ownsLowPower: false) == nil, "Exactly 80°C must not trigger")
        expect(policy.sample(81, at: 2, ownsLowPower: false) == nil, "Debounce begins")
        expect(policy.sample(82, at: 6, ownsLowPower: false) == nil, "Short spike ignored")
        expect(policy.sample(83, at: 8, ownsLowPower: false) == .enable, "Sustained heat triggers")
        policy.didEnable(at: 8)
        for time in stride(from: 10.0, to: 128.0, by: 2) {
            expect(policy.sample(65, at: time, ownsLowPower: true) == nil, "Minimum 120-second hold")
        }
        expect(policy.sample(65, at: 128, ownsLowPower: true) == .disable, "Cool and minimum hold elapsed")
        policy.didDisable(at: 128)
        expect(policy.sample(90, at: 130, ownsLowPower: false) == .enable, "Emergency threshold immediate")
        policy.didEnable(at: 130)
        expect(policy.holdDuration == 240, "Rebound doubles hold")
        policy.didDisable(at: 400)
        policy.didEnable(at: 420)
        expect(policy.holdDuration == 480, "Second rebound doubles hold")
        policy.didDisable(at: 1000)
        policy.didEnable(at: 1020)
        expect(policy.holdDuration == 600, "Hold capped at ten minutes")
        policy.didDisable(at: 1700)
        policy.didEnable(at: 2400)
        expect(policy.holdDuration == 120, "Long stable period resets hold")

        policy = ThermalPolicy()
        expect(policy.sample(85, at: 0, ownsLowPower: false) == nil, "Initial hot sample")
        expect(policy.sample(nil, at: 4, ownsLowPower: false) == nil, "Missing sample")
        expect(policy.sample(85, at: 8, ownsLowPower: false) == nil, "Missing sample resets debounce")
        expect(policy.sample(85, at: 100, ownsLowPower: false) == nil, "Sleep gap resets debounce")
        expect(policy.sample(.nan, at: 101, ownsLowPower: false) == nil, "NaN cannot cause transition")
        policy.didEnable(at: 0)
        for time in stride(from: 110.0, through: 150.0, by: 2) {
            expect(policy.sample(65, at: time, ownsLowPower: true) == nil, "Need continuous 45-second cooling window")
        }
        expect(policy.sample(69, at: 152, ownsLowPower: true) == nil, "Rising temperature resets recovery")
        expect(policy.sample(nil, at: 154, ownsLowPower: true) == nil, "Sensor loss never restores power")
        expect(policy.sample(65, at: 300, ownsLowPower: true) == nil, "Wake requires fresh cooling window")
        for time in stride(from: 302.0, through: 344.0, by: 2) {
            expect(policy.sample(65, at: time, ownsLowPower: true) == nil, "Fresh window still accumulating")
        }
        expect(policy.sample(65, at: 346, ownsLowPower: true) == .disable, "Fresh continuous window releases")
        expect(policy.interval(temperature: 50, ownsLowPower: false) == 5, "Idle sampling")
        expect(policy.interval(temperature: 76, ownsLowPower: false) == 2, "Near-threshold sampling")
        expect(policy.interval(temperature: 60, ownsLowPower: true) == 2, "Cooling sampling")

        policy = ThermalPolicy()
        expect(policy.interval(temperature: 50, ownsLowPower: false, menuVisible: false) == 10, "Hidden idle checks back off")
        expect(policy.interval(temperature: 78, ownsLowPower: false, menuVisible: false) == 2, "Hidden approaching heat still polls fast")
        expect(policy.interval(temperature: 85, ownsLowPower: false, menuVisible: false, lowPowerActive: true) == 40, "User-owned Low Power Mode needs only slow checks")
        policy.didEnable(at: 0)
        expect(policy.interval(temperature: 65, ownsLowPower: true, menuVisible: false, lowPowerActive: true, at: 40) == 40, "Do not oversample during minimum hold")
        expect(policy.sample(65, at: 40, ownsLowPower: true) == nil, "First slow cool reading cannot release")
        expect(policy.sample(65, at: 80, ownsLowPower: true) == nil, "40-second gaps cannot count as continuous cooling")
        expect(policy.interval(temperature: 65, ownsLowPower: true, menuVisible: false, lowPowerActive: true, at: 80) == 2, "Near recovery switches to fast verification")
        expect(policy.interval(temperature: 72, ownsLowPower: true, menuVisible: false, lowPowerActive: true, at: 80) == 40, "Still warm means slow checks")
        expect(policy.interval(temperature: 85, ownsLowPower: true, menuVisible: true, lowPowerActive: true, at: 80) == 2, "Opening menu restores live stats")
        for time in stride(from: 82.0, through: 124.0, by: 2) {
            expect(policy.sample(65, at: time, ownsLowPower: true) == nil, "Recovery requires fresh dense window")
        }
        expect(policy.sample(65, at: 126, ownsLowPower: true) == .disable, "Adaptive slow-to-fast cycle still restores performance")

        let mixed = try PowerSettings.parse("Battery Power:\n lowpowermode 1\nAC Power:\n lowpowermode 0\n")
        expect(mixed.battery && !mixed.charger && !mixed.bothOff && !mixed.bothOn, "Mixed user profiles are preserved")
        do {
            _ = try PowerSettings.parse("Battery Power:\n lowpowermode 1\n")
            preconditionFailure("Missing AC profile must fail closed")
        } catch { checks += 1 }
        do {
            _ = try PowerSettings.parse("Battery Power:\n lowpowermode 2\nAC Power:\n lowpowermode 0\n")
            preconditionFailure("Unknown power values must fail closed")
        } catch { checks += 1 }
        for battery in [0, 1] {
            for charger in [0, 1] {
                let native = try PowerSettings.parse([
                    "Battery Power": ["LowPowerMode": battery],
                    "AC Power": ["LowPowerMode": charger]
                ])
                expect(native == PowerSettings(battery: battery == 1, charger: charger == 1),
                       "Native reader preserves every combination, including mixed profiles")
            }
        }
        for invalid: [String: Any] in [
            [:],
            ["Battery Power": ["LowPowerMode": 1]],
            ["Battery Power": ["LowPowerMode": 1], "AC Power": [:]],
            ["Battery Power": ["LowPowerMode": 2], "AC Power": ["LowPowerMode": 0]],
            ["Battery Power": ["LowPowerMode": 0.5], "AC Power": ["LowPowerMode": 0]],
            ["Battery Power": ["LowPowerMode": "1"], "AC Power": ["LowPowerMode": 0]]
        ] {
            do {
                _ = try PowerSettings.parse(invalid)
                preconditionFailure("Missing or unknown native profile values must not be guessed")
            } catch { checks += 1 }
        }
        print("Passed \(checks) policy and power-profile checks. No power settings changed.")

        if CommandLine.arguments.contains("--sensors") {
            let hardware = Hardware.current()
            let sample = TemperatureSample.read(hardware)
            print("Read-only hardware check: \(hardware.name) (\(hardware.model))")
            for key in sample.values.keys.sorted() { print(String(format: "%@: %.1f°C", key, sample.values[key]!)) }
            if hardware.supported { expect(sample.hottest != nil, "Supported hardware must return real CPU temperatures") }
            let cachedSample = TemperatureSample.read(hardware)
            if hardware.supported { expect(cachedSample.hottest != nil, "Cached metadata still returns live temperatures") }
            guard let preferences = CorePower.copyPowerPreferences() as? [String: Any] else {
                preconditionFailure("Native profile SPI unavailable on this test machine")
            }
            let native = try PowerSettings.parse(preferences)
            let subprocess = try PowerSettings.parse(PowerControl.run("/usr/bin/pmset", ["-g", "custom"]))
            expect(native == subprocess, "Native battery and AC profiles must match pmset")
            print("Current profiles: \(try PowerControl.settings())")
            print("Native profile reader matches pmset; cached sensor reads succeeded.")
            SMCAccess.close()
        }
    }
}
