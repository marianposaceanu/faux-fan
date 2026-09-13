import AppKit
import Combine

/// UI snapshot adapter. Only the headless core owns sensors, thermal decisions and power writes.
@MainActor
final class Monitor: ObservableObject {
    @Published var sample = TemperatureSample(values: [:])
    @Published var settings: PowerSettings?
    @Published var enabled = false
    @Published var ownsLowPower = false
    @Published var busy = false
    @Published var error: String?
    @Published var policy = ThermalPolicy() // Preview fixtures only.
    @Published private(set) var menuVisible = false
    @Published private(set) var connected = false
    @Published private var coreInterval: TimeInterval?
    @Published private var coreHold: TimeInterval = 120
    @Published private var coreSettings = ThermalSettings.defaults
    @Published private var corePendingHold: TimeInterval = 0
    let hardware: Hardware
    let preview: Bool
    private var timer: Timer?
    private var remoteVisible = false
    private var immediateRefresh = false

    var holdDuration: TimeInterval { preview ? policy.holdDuration : coreHold }
    /// Always the core's effective settings: it owns the policy, so the menu must
    /// never print the compiled defaults while a configured core runs something else.
    var thermalSettings: ThermalSettings { preview ? policy.settings : coreSettings }
    var pendingHold: TimeInterval { preview ? 0 : corePendingHold }
    var nextPollInterval: TimeInterval? {
        if !preview { return coreInterval }
        guard menuVisible || enabled || ownsLowPower else { return nil }
        return policy.interval(temperature: sample.hottest, ownsLowPower: ownsLowPower,
                               menuVisible: menuVisible, lowPowerActive: lowPowerActive,
                               at: ProcessInfo.processInfo.systemUptime)
    }
    var pollTolerance: TimeInterval {
        ThermalPolicy.tolerance(interval: nextPollInterval ?? 0, menuVisible: menuVisible)
    }
    var lowPowerActive: Bool {
        preview ? settings?.bothOn == true : ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    var status: String {
        if !hardware.supported { return "Unsupported hardware" }
        if error != nil { return "Needs attention" }
        if sample.hottest == nil { return "Waiting for CPU sensors" }
        if ownsLowPower { return "Active · cooling down" }
        if let settings, !settings.bothOff { return "Low Power Mode · managed by you" }
        return enabled ? "Watching temperatures" : "Paused · monitoring only"
    }

    init(preview: Bool = false) {
        self.preview = preview
        hardware = preview ? Hardware(model: "Mac16,12", name: "MacBook Air · M4", keys: ["Tp01"]) : .current()
    }

    private func apply(_ snapshot: CoreSnapshot) {
        connected = true
        enabled = snapshot.enabled
        ownsLowPower = snapshot.owns
        settings = snapshot.profilesValid ? PowerSettings(battery: snapshot.battery, charger: snapshot.charger) : nil
        coreInterval = snapshot.interval > 0 ? snapshot.interval : nil
        coreHold = snapshot.hold
        coreSettings = snapshot.settings
        corePendingHold = snapshot.pendingHold
        let message = snapshot.error
        error = message.isEmpty ? nil : message
        var readings: [String: Double] = [:]
        for (key, value) in zip(snapshot.keys, snapshot.values) where !key.isEmpty && value.isFinite {
            readings[key] = value
        }
        sample = TemperatureSample(values: readings)
    }

    func start() {
        guard !preview, !busy else { return }
        busy = true
        Task {
            defer { busy = false; schedule() }
            do { apply(try await Task.detached { try CoreClient.connect() }.value) }
            catch { self.error = error.localizedDescription; connected = false }
        }
    }

    func setMenuVisible(_ visible: Bool) {
        guard menuVisible != visible else { return }
        menuVisible = visible
        immediateRefresh = true
        if visible && !connected && !busy {
            start() // Retry on user interaction, not with hidden background polling.
            return
        }
        if !busy { schedule() }
    }

    private func schedule() {
        timer?.invalidate()
        guard !preview, connected else { return }
        guard menuVisible || remoteVisible != menuVisible else { return }
        let interval = immediateRefresh || remoteVisible != menuVisible ? 0 : min(nextPollInterval ?? 5, 5)
        let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.poll() }
        }
        next.tolerance = interval == 0 ? 0 : 0.3
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    func poll() async {
        guard !preview, !busy else { return }
        busy = true
        let visible = menuVisible
        immediateRefresh = false
        defer { busy = false; schedule() }
        do {
            apply(try await Task.detached { try CoreClient.request(visible ? .visible : .hidden) }.value)
            remoteVisible = visible
        } catch { self.error = error.localizedDescription; connected = false }
    }

    func toggleAutomation() {
        guard !busy, !preview, connected, hardware.supported else { return }
        busy = true
        let disabling = enabled
        Task {
            defer { busy = false; schedule() }
            do {
                if !disabling && !FileManager.default.fileExists(atPath: PowerControl.permissionPath) {
                    let alert = NSAlert()
                    alert.messageText = "Allow automatic Low Power Mode?"
                    alert.informativeText = "An administrator password is required once. This grants your user account permission to run only ‘pmset -a lowpowermode 0’ and ‘pmset -a lowpowermode 1’ without a password, on battery and charger. Other processes running as your user can also run these two commands. Remove this permission from the menu at any time."
                    alert.addButton(withTitle: "Authorize")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    try await Task.detached { try PowerControl.authorize() }.value
                }
                apply(try await Task.detached { try CoreClient.request(disabling ? .pause : .enable) }.value)
            } catch { self.error = error.localizedDescription }
        }
    }

    func removePermission() {
        guard !busy, !preview, connected else { return }
        busy = true
        Task {
            defer { busy = false; schedule() }
            do {
                apply(try await Task.detached { try CoreClient.request(.pause) }.value)
                guard !ownsLowPower, error == nil else { return }
                try await Task.detached { try PowerControl.revoke() }.value
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Saves all three settings in one atomic write, then asks a core that is
    /// already running to re-read them. Deliberately not a thermal control: it
    /// never starts the core, never enables automation, and never touches the
    /// ownership journal or the sudoers permission.
    func saveSettings(_ settings: ThermalSettings) async -> SettingsOutcome {
        await store { try SettingsStore.save(settings) }
    }

    /// The explicit repair: replaces the file whatever state it is in.
    func restoreDefaultSettings() async -> SettingsOutcome {
        await store { try SettingsStore.restoreDefaults() }
    }

    private func store(_ write: @escaping @Sendable () throws -> ThermalSettings) async -> SettingsOutcome {
        guard !preview else { return .notSaved("Preview builds do not write the settings file.") }
        guard !busy else { return .notSaved("Faux Fan is busy with another operation. Try again in a moment.") }
        busy = true
        defer { busy = false; schedule() }
        do { _ = try await Task.detached { try write() }.value } catch {
            // The file was not modified, so nothing about the UI's view changed.
            return .notSaved(describe(error))
        }
        do {
            guard let snapshot = try await Task.detached(operation: { try CoreClient.requestIfRunning(.reloadConfig) }).value
            else {
                connected = false
                return .savedCoreStopped
            }
            // The reply is the core's own effective state, so the menu's values
            // refresh from this request instead of from extra hidden polling.
            apply(snapshot)
            guard snapshot.configNotice.isEmpty else { return .savedNotApplied(snapshot.configNotice) }
            return .savedAndApplied
        } catch {
            // Saved, but nothing may be claimed about what the core is running.
            self.error = describe(error)
            connected = false
            return .savedNotApplied(describe(error))
        }
    }

    private func describe(_ error: Error) -> String {
        (error as? CoreFailure)?.message ?? error.localizedDescription
    }

    func hideInterface() async -> Bool {
        guard !busy else { return false }
        if preview { return true }
        busy = true
        defer { busy = false }
        do {
            apply(try await Task.detached { try CoreClient.request(.hidden) }.value)
            timer?.invalidate()
            return true // Deliberately do not pause, restore or stop the core.
        } catch { self.error = error.localizedDescription; connected = false; return false }
    }

    func prepareToQuit() async -> Bool {
        guard !busy else { return false }
        if preview { return true }
        timer?.invalidate()
        busy = true
        defer { busy = false }
        do {
            let snapshot = try await Task.detached { try CoreClient.request(.stop) }.value
            apply(snapshot)
            if snapshot.stopped { return true }
        } catch { self.error = error.localizedDescription; connected = false }
        schedule()
        return false
    }
}
