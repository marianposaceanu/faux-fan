import Foundation

struct Hardware {
    let model: String
    let name: String
    let keys: [String]
    var supported: Bool { !keys.isEmpty }

    static func current() -> Hardware {
        let hardware = CoreHardware.current()
        return Hardware(model: hardware.model, name: hardware.name, keys: hardware.keys)
    }
}

struct TemperatureSample {
    let values: [String: Double]
    var hottest: Double? { values.values.max() }
    var average: Double? {
        values.isEmpty ? nil : values.values.reduce(0, +) / Double(values.count)
    }

    static func read(_ hardware: Hardware) -> TemperatureSample {
        let native = CoreHardware.current()
        guard hardware.model == native.model else { return TemperatureSample(values: [:]) }
        let values = native.temperatures()
        return TemperatureSample(values: Dictionary(uniqueKeysWithValues: zip(hardware.keys, values).filter { $0.1.isFinite }))
    }
}
