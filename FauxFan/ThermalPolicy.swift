/// Pure thermal state machine: monotonic seconds in, decisions out. No I/O or settings writes.
struct ThermalPolicy {
    enum Decision: Equatable { case enable, disable }
    private(set) var holdDuration = 120.0
    private(set) var coolingSince: Double?
    private var hotSince: Double?
    private var coolSince: Double?
    private var lastSample: Double?
    private var lastRelease: Double?
    private var previous: Double?
    private(set) var trend = 0.0

    mutating func sample(_ temperature: Double?, at now: Double, ownsLowPower: Bool) -> Decision? {
        guard let temperature, temperature.isFinite else {
            hotSince = nil
            coolSince = nil
            previous = nil
            lastSample = nil
            return nil
        }
        let gap = lastSample.map { now - $0 } ?? 0
        // Sparse polling and sleep must never masquerade as continuous cooling.
        if gap > 15 {
            hotSince = nil
            coolSince = nil
            previous = nil
        }
        trend = gap > 0 && gap <= 15 ? (temperature - (previous ?? temperature)) / gap : 0
        previous = temperature
        lastSample = now
        if ownsLowPower {
            hotSince = nil
            coolSince = temperature < 70 && trend <= 0.1 ? (coolSince ?? now) : nil
            if let coolingSince, let coolSince,
                now - coolingSince >= holdDuration, now - coolSince >= 45
            {
                return .disable
            }
        } else {
            coolSince = nil
            hotSince = temperature > 80 ? (hotSince ?? now) : nil
            if let hotSince, temperature >= 90 || now - hotSince >= 6 { return .enable }
        }
        return nil
    }

    mutating func didEnable(at now: Double) {
        // Repeated reheating lengthens the hold, capped at ten minutes.
        holdDuration = lastRelease.map { now - $0 < 600 } == true ? min(600, holdDuration * 2) : 120
        coolingSince = now
        hotSince = nil
        coolSince = nil
    }

    mutating func didDisable(at now: Double) {
        lastRelease = now
        coolingSince = nil
        hotSince = nil
        coolSince = nil
    }

    func interval(
        temperature: Double?, ownsLowPower: Bool, menuVisible: Bool = true,
        lowPowerActive: Bool = false, at now: Double = 0
    ) -> Double {
        if !menuVisible {
            if lowPowerActive {
                if ownsLowPower, let coolingSince, let temperature, temperature < 70,
                    now - coolingSince >= holdDuration - 45
                {
                    return 2
                }
                return 40
            }
            return ownsLowPower || (temperature ?? 0) >= 75 ? 2 : 10
        }
        guard let temperature, !temperature.isNaN else { return 5 }
        return ownsLowPower || temperature >= 75 ? 2 : 5
    }

    static func tolerance(interval: Double, menuVisible: Bool) -> Double {
        !menuVisible && interval >= 10 ? interval * 0.1 : 0.3
    }
}
