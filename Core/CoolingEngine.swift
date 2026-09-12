import CoreFoundation
import Darwin

/// Effects are explicit so safety tests can simulate failures without permission or real power writes.
/// They are `@Sendable` because the runtime hands a whole engine value to its
/// serial worker; the compiler, not a convention, checks that transfer.
struct CoreEnvironment: Sendable {
    var now: @Sendable () -> Double = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }
    var wall: @Sendable () -> Double = CFAbsoluteTimeGetCurrent
    var temperatures: @Sendable () -> [Double]
    var readPower: @Sendable (Bool) throws -> CorePower = { try CorePower.read(fresh: $0) }
    var writePower: @Sendable (Bool) throws -> Void = { try CorePower.set(enabled: $0) }
    var activePower: @Sendable (CorePower) -> Bool = { $0.active }
    var save: @Sendable (Bool, Bool) -> Bool = OwnershipJournal.save
    /// Reading the settings file is ordinary blocking file I/O, so it runs on the
    /// same serial worker as every other effect, never on the cooperative executor.
    var loadConfig: @Sendable () -> CoreConfig.Loaded = { CoreConfig.load() }
}

enum OwnershipJournal {
    // Created per use: an immutable CFString is not `Sendable`, and the journal
    // is written only on ownership changes, not on the polling path.
    private static var domain: CFString { string("dev.fauxfan.app") }
    private static func string(_ value: String) -> CFString {
        value.withCString { CFStringCreateWithCString(nil, $0, CFStringBuiltInEncodings.UTF8.rawValue)! }
    }
    static func load() -> (enabled: Bool, owns: Bool) {
        #if CORE_READ_ONLY || CORE_TESTING
            return (false, false)
        #else
            return (
                CFPreferencesGetAppBooleanValue(string("automationEnabled"), domain, nil),
                CFPreferencesGetAppBooleanValue(string("ownsLowPower"), domain, nil)
            )
        #endif
    }
    static func save(enabled: Bool, owns: Bool) -> Bool {
        #if CORE_READ_ONLY || CORE_TESTING
            return true
        #else
            CFPreferencesSetAppValue(string("automationEnabled"), enabled ? kCFBooleanTrue : kCFBooleanFalse, domain)
            CFPreferencesSetAppValue(string("ownsLowPower"), owns ? kCFBooleanTrue : kCFBooleanFalse, domain)
            return CFPreferencesAppSynchronize(domain)
        #endif
    }
}

/// Single-owner state machine. Exactly one worker mutates a given value at a
/// time: the runtime transfers it in, the worker returns the updated copy.
struct CoolingEngine: Sendable {
    private(set) var state = CoreSnapshot()
    private var policy = ThermalPolicy()
    /// The configuration the engine is running. Retained when a later read finds
    /// the file unreadable, so a bad hand edit never reverts a running policy.
    private var configured = ThermalSettings.defaults
    private let environment: CoreEnvironment
    private(set) var visibleUntil = 0.0
    var nextSample = 0.0
    private var profilesAt = 0.0
    private var lastWall: Double?
    var now: Double { environment.now() }
    var visible: Bool { now < visibleUntil }
    var hottest: Double? { state.values.lazy.filter { $0.isFinite }.max() }

    init(hardware: CoreHardware, environment: CoreEnvironment, saved: (enabled: Bool, owns: Bool)) {
        self.environment = environment
        state.supported = !hardware.keys.isEmpty
        state.model = hardware.model
        state.name = hardware.name
        state.keys = hardware.keys
        state.enabled = state.supported && saved.enabled
        state.owns = state.supported && saved.owns
        reloadConfig()
        if state.owns { policy.didEnable(at: now) }
        if state.enabled || state.owns { sample(freshDetails: true) }
        cadence()
    }

    @discardableResult private mutating func save() -> Bool {
        guard environment.save(state.enabled, state.owns) else {
            state.enabled = false
            state.error = "Cannot save cooling ownership. Automation paused; reopen the app to recover."
            return false
        }
        return true
    }

    private mutating func failure(_ error: Error) {
        state.error = (error as? CoreFailure)?.message ?? String(describing: error)
        state.enabled = false
        save()  // Keep ownership journaled even if the write or restore failed.
    }

    /// Re-reads the settings file and applies whatever is safe to apply now.
    /// An unreadable or invalid file produces a notice and keeps the settings
    /// already in use; it never pauses automation or guesses at ownership.
    /// Returns whether new settings were actually adopted.
    @discardableResult mutating func reloadConfig() -> Bool {
        let loaded = environment.loadConfig()
        state.configPresent = loaded.present
        state.configNotice = loaded.notice
        guard let settings = loaded.settings else { return false }
        configured = settings
        policy.apply(settings, ownsLowPower: state.owns)
        return true
    }

    mutating func cadence() {
        state.settings = policy.settings
        state.pendingHold = policy.stagedHold ?? 0
        state.interval =
            state.supported && (visible || state.enabled || state.owns)
            ? policy.interval(
                temperature: hottest, ownsLowPower: state.owns, menuVisible: visible,
                lowPowerActive: state.active, at: now) : 0
        state.hold = policy.holdDuration
    }

    private mutating func profiles(fresh: Bool) -> Bool {
        do {
            let power = try environment.readPower(fresh)
            state.profilesValid = true
            state.battery = power.battery
            state.charger = power.charger
            state.active = environment.activePower(power)
            profilesAt = now
            return true
        } catch {
            state.profilesValid = false
            failure(error)
            return false
        }
    }

    @discardableResult private mutating func restore() -> Bool {
        guard state.owns else { return true }
        guard profiles(fresh: true) else { return false }
        // Never undo manual/mixed profiles. Only reverse our still-matching write.
        if state.battery && state.charger {
            do { try environment.writePower(false) } catch {
                failure(error)
                return false
            }
            state.battery = false
            state.charger = false
            state.active = false
        }
        state.owns = false
        policy.didDisable(at: now)
        return save()
    }

    mutating func sample(freshDetails: Bool) {
        guard state.supported else { return }
        state.values = environment.temperatures()
        let time = now
        let wall = environment.wall()
        if let lastWall, wall - lastWall > 15 { _ = policy.sample(nil, at: time, ownsLowPower: state.owns) }
        lastWall = wall
        let decision = policy.sample(hottest, at: time, ownsLowPower: state.owns)
        let transition = state.enabled && (decision == .enable || (decision == .disable && state.owns))
        if freshDetails || !state.profilesValid || time - profilesAt >= (visible ? 5 : 40) || transition {
            guard profiles(fresh: transition) else { return }
        } else {
            state.active = environment.activePower(CorePower(battery: state.battery, charger: state.charger))
        }
        if state.owns && !(state.battery && state.charger) {
            state.owns = false
            state.enabled = false
            policy = ThermalPolicy(settings: configured)
            // A failed privileged write leaves ownership recorded with the setting off,
            // which looks exactly like a user change. Never overwrite the real cause.
            if state.error.isEmpty {
                state.error = "Power settings changed outside Faux Fan. Automation paused to respect your choice."
            }
            save()
            return
        }
        if state.enabled && decision == .enable && !state.battery && !state.charger {
            state.owns = true
            guard save() else { return }  // Journal BEFORE crossing the privilege boundary.
            do { try environment.writePower(true) } catch {
                failure(error)
                return
            }
            state.battery = true
            state.charger = true
            state.active = true
            policy.didEnable(at: now)
        } else if state.enabled && decision == .disable && state.owns {
            restore()
        }
    }

    mutating func command(_ request: CoreCommand?) {
        switch request {
        case .status: break  // Hidden status requests reuse the snapshot, not hardware I/O.
        case .visible:
            let opening = !visible
            visibleUntil = now + 8  // A crashed UI cannot leave fast polling enabled forever.
            if opening || nextSample == 0 || now >= nextSample {
                sample(freshDetails: opening)
                nextSample = 0
            }
        case .hidden:
            visibleUntil = 0
            nextSample = 0
        case .enable:
            sample(freshDetails: true)
            guard state.supported, hottest != nil, state.profilesValid else {
                state.error = "Valid CPU sensors and both power profiles are required to enable cooling."
                cadence()
                return
            }
            state.error = ""
            policy = ThermalPolicy(settings: configured)
            if state.owns { policy.didEnable(at: now) }
            state.enabled = true
            save()
            nextSample = 0
        case .pause, .stop:
            state.error = ""
            state.enabled = false
            if save() && restore() { state.stopped = request == .stop }
            nextSample = 0
        case .reloadConfig:
            // New thresholds change the polling cadence, so an accepted reload
            // must reschedule: otherwise a lowered start-celsius would wait out
            // the deadline the previous, slower cadence had already committed to.
            if reloadConfig() { nextSample = 0 }
        case nil:
            state.error = "Unknown core command. " + CoreSnapshot.mismatchMessage
        }
        cadence()
    }
}
