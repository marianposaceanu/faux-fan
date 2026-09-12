/// The three user-configurable thermal settings, shared by the core, the CLI and
/// the UI. Everything else in the policy — arming debounce, recovery window,
/// polling cadences, rebound doubling, ownership protections — stays automatic so
/// a settings file cannot produce an unreviewed combination of safety rules.
struct ThermalSettings: Equatable, Sendable {
    static let defaults = ThermalSettings()

    /// Fixed, and deliberately independent of arming: reaching this temperature
    /// enables cooling on the next sample with no debounce. Configuring a start
    /// of 90°C therefore still cools; it only removes the earlier warning band.
    static let immediateCelsius = 90.0
    /// Unchanged: reheating within ten minutes of a restore lengthens the hold.
    static let reboundWindow = 600.0
    /// Continuous cooling required before a restore, regardless of the hold.
    static let recoveryWindow = 45.0
    /// Continuous heat required to arm below the immediate threshold.
    static let armingWindow = 6.0

    /// Conservative bounds, not a thermal certification: they keep the configured
    /// policy inside the band this project has actually been exercised in.
    static let startRange = 50.0...90.0
    static let recoveryRange = 30.0...85.0
    static let holdRange = 60.0...600.0
    /// Recovery must stay clearly below arming so a cycle cannot immediately rearm.
    static let separation = 5.0

    var startCelsius = 80.0
    var recoveryCelsius = 70.0
    var minimumHoldSeconds = 120.0

    /// Near-threshold polling begins five degrees below arming.
    var nearHotCelsius: Double { startCelsius - Self.separation }
    /// The rebound cap never falls below the configured base hold.
    var maximumHoldSeconds: Double { max(600, minimumHoldSeconds) }

    /// Field names are the CLI argument names and the settings-file keys, so the
    /// file, `config set`, and every diagnostic use one vocabulary.
    enum Field: String, CaseIterable, Sendable {
        case startCelsius = "start-celsius"
        case recoveryCelsius = "recovery-celsius"
        case minimumHoldSeconds = "minimum-hold-seconds"

        var unit: String { self == .minimumHoldSeconds ? "seconds" : "°C" }
        var range: ClosedRange<Double> {
            switch self {
            case .startCelsius: return ThermalSettings.startRange
            case .recoveryCelsius: return ThermalSettings.recoveryRange
            case .minimumHoldSeconds: return ThermalSettings.holdRange
            }
        }
    }

    subscript(field: Field) -> Double {
        get {
            switch field {
            case .startCelsius: return startCelsius
            case .recoveryCelsius: return recoveryCelsius
            case .minimumHoldSeconds: return minimumHoldSeconds
            }
        }
        set {
            switch field {
            case .startCelsius: startCelsius = newValue
            case .recoveryCelsius: recoveryCelsius = newValue
            case .minimumHoldSeconds: minimumHoldSeconds = newValue
            }
        }
    }

    /// Values are rejected, never clamped: a silently adjusted threshold would
    /// misreport the policy that is actually running.
    static func problem(_ field: Field, _ value: Double) -> String? {
        guard value.isFinite else { return "\(field.rawValue) must be a finite number." }
        guard field.range.contains(value) else {
            return "\(field.rawValue) must be between \(number(field.range.lowerBound)) and "
                + "\(number(field.range.upperBound)) \(field.unit)."
        }
        return nil
    }

    /// Checked after every field so a single `config set` cannot leave the pair
    /// in a state where a restore would immediately rearm cooling.
    var crossFieldProblem: String? {
        guard recoveryCelsius <= startCelsius - Self.separation else {
            return "recovery-celsius must be at least \(Self.number(Self.separation))°C below start-celsius "
                + "(start-celsius \(Self.number(startCelsius))°C allows at most "
                + "\(Self.number(startCelsius - Self.separation))°C)."
        }
        return nil
    }

    var problem: String? {
        for field in Field.allCases {
            if let problem = Self.problem(field, self[field]) { return problem }
        }
        return crossFieldProblem
    }

    /// Whole values print without a decimal point so the file and the CLI read
    /// the way a person would write them. Swift's own description covers the rest,
    /// which keeps this shared type free of Foundation.
    static func number(_ value: Double) -> String {
        value.isFinite && value == value.rounded() && abs(value) < 1e15
            ? String(Int64(value)) : "\(value)"
    }
}

/// Pure thermal state machine: monotonic seconds in, decisions out. No I/O or settings writes.
struct ThermalPolicy {
    enum Decision: Equatable { case enable, disable }
    private(set) var settings: ThermalSettings
    private(set) var holdDuration: Double
    /// A shorter minimum hold that must not cut an owned cooling cycle short.
    /// Nil once a new cycle picks the configured value up.
    private(set) var stagedHold: Double?
    private(set) var coolingSince: Double?
    private var hotSince: Double?
    private var coolSince: Double?
    private var lastSample: Double?
    private var lastRelease: Double?
    private var previous: Double?
    /// How many times the hold has doubled in the current rebound chain. Tracked
    /// separately from `holdDuration` so the chain always scales the configured
    /// base hold rather than a value produced under earlier settings.
    private var escalation = 1.0
    private(set) var trend = 0.0

    init(settings: ThermalSettings = .defaults) {
        self.settings = settings
        holdDuration = settings.minimumHoldSeconds
    }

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
            coolSince = temperature < settings.recoveryCelsius && trend <= 0.1 ? (coolSince ?? now) : nil
            if let coolingSince, let coolSince,
                now - coolingSince >= holdDuration, now - coolSince >= ThermalSettings.recoveryWindow
            {
                return .disable
            }
        } else {
            coolSince = nil
            // The immediate threshold is deliberately independent of arming, so a
            // configured start of 90°C still cools rather than never triggering.
            if temperature >= ThermalSettings.immediateCelsius {
                hotSince = hotSince ?? now
                return .enable
            }
            hotSince = temperature > settings.startCelsius ? (hotSince ?? now) : nil
            if let hotSince, now - hotSince >= ThermalSettings.armingWindow { return .enable }
        }
        return nil
    }

    /// Applies new settings between engine operations. Continuous-temperature
    /// windows measured against the old thresholds are discarded rather than
    /// counted, and an owned cooling cycle is never shortened. Returns the staged
    /// minimum hold when one could not be applied yet.
    @discardableResult mutating func apply(_ updated: ThermalSettings, ownsLowPower: Bool) -> Double? {
        guard updated != settings else { return stagedHold }
        let thresholdsChanged =
            updated.startCelsius != settings.startCelsius || updated.recoveryCelsius != settings.recoveryCelsius
        let previousHold = settings.minimumHoldSeconds
        settings = updated
        if thresholdsChanged {
            hotSince = nil
            coolSince = nil
            previous = nil
            lastSample = nil
            trend = 0
        }
        // The rebound chain was built from the previous base hold; restart it so
        // the next cycle scales the value the user actually configured.
        if updated.minimumHoldSeconds != previousHold { escalation = 1 }
        if ownsLowPower && updated.minimumHoldSeconds < holdDuration {
            stagedHold = updated.minimumHoldSeconds  // Applies to the next cycle.
        } else {
            holdDuration = ownsLowPower ? max(holdDuration, updated.minimumHoldSeconds) : updated.minimumHoldSeconds
            stagedHold = nil
        }
        return stagedHold
    }

    mutating func didEnable(at now: Double) {
        // Repeated reheating lengthens the hold, capped at ten minutes or the
        // configured base hold, whichever is longer.
        escalation = lastRelease.map { now - $0 < ThermalSettings.reboundWindow } == true ? escalation * 2 : 1
        holdDuration = min(settings.maximumHoldSeconds, settings.minimumHoldSeconds * escalation)
        stagedHold = nil
        coolingSince = now
        hotSince = nil
        coolSince = nil
    }

    mutating func didDisable(at now: Double) {
        lastRelease = now
        stagedHold = nil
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
                if ownsLowPower, let coolingSince, let temperature, temperature < settings.recoveryCelsius,
                    now - coolingSince >= holdDuration - ThermalSettings.recoveryWindow
                {
                    return 2
                }
                return 40
            }
            return ownsLowPower || (temperature ?? 0) >= settings.nearHotCelsius ? 2 : 10
        }
        guard let temperature, !temperature.isNaN else { return 5 }
        return ownsLowPower || temperature >= settings.nearHotCelsius ? 2 : 5
    }

    static func tolerance(interval: Double, menuVisible: Bool) -> Double {
        !menuVisible && interval >= 10 ? interval * 0.1 : 0.3
    }
}
