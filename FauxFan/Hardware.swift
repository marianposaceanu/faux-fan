import Foundation

struct Hardware {
    let model: String
    let name: String
    let keys: [String]
    var supported: Bool { !keys.isEmpty }

    static func current() -> Hardware {
        let hardware = ff_hardware_current()
        let model = withUnsafeBytes(of: hardware.model) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let keys = withUnsafeBytes(of: hardware.keys) {
            $0.bindMemory(to: UnsafePointer<CChar>?.self).prefix(Int(hardware.count)).compactMap { $0.map { String(cString: $0) } }
        }
        return Hardware(model: model, name: String(cString: hardware.name), keys: keys)
    }
}

struct TemperatureSample {
    let values: [String: Double]
    var hottest: Double? { values.values.max() }
    var average: Double? {
        values.isEmpty ? nil : values.values.reduce(0, +) / Double(values.count)
    }

    static func read(_ hardware: Hardware) -> TemperatureSample {
        var native = ff_hardware_current()
        guard hardware.model == Hardware.current().model else { return TemperatureSample(values: [:]) }
        var values = [Double](repeating: .nan, count: 20)
        ff_temperatures(&native, &values)
        return TemperatureSample(values: Dictionary(uniqueKeysWithValues: zip(hardware.keys, values).filter { $0.1.isFinite }))
    }
}
