import Foundation

/// Monotonic seconds in, decisions out. No I/O, timers, or settings side effects.
struct ThermalPolicy {
    enum Decision: Equatable { case enable, disable }
    private var policy: ff_policy

    init() {
        policy = ff_policy()
        ff_policy_init(&policy)
    }

    private static func optional(_ value: Double) -> Double? {
        value.isNaN ? nil : value
    }

    private static func native(_ value: Double?) -> Double {
        value ?? .nan
    }

    var holdDuration: TimeInterval { policy.hold_duration }
    var coolingSince: TimeInterval? { Self.optional(policy.cooling_since) }
    var trend: Double { policy.trend }

    mutating func sample(_ temperature: Double?, at now: TimeInterval, ownsLowPower: Bool) -> Decision? {
        switch ff_policy_sample(&policy, Self.native(temperature), now, ownsLowPower) {
        case 1: return .enable
        case 2: return .disable
        default: return nil
        }
    }

    mutating func didEnable(at now: TimeInterval) {
        ff_policy_enabled(&policy, now)
    }

    mutating func didDisable(at now: TimeInterval) {
        ff_policy_disabled(&policy, now)
    }

    func interval(temperature: Double?, ownsLowPower: Bool, menuVisible: Bool = true,
                  lowPowerActive: Bool = false, at now: TimeInterval = 0) -> TimeInterval {
        withUnsafePointer(to: policy) {
            ff_policy_interval($0, Self.native(temperature), ownsLowPower,
                               menuVisible, lowPowerActive, now)
        }
    }
}
