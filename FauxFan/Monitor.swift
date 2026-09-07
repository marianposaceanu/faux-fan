import AppKit
import Combine

/// UI snapshot adapter. Only the C core owns sensors, thermal decisions and power writes.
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
    let hardware: Hardware
    let preview: Bool
    private var timer: Timer?
    private var remoteVisible = false
    private var immediateRefresh = false

    var holdDuration: TimeInterval { preview ? policy.holdDuration : coreHold }
    var nextPollInterval: TimeInterval? {
        if !preview { return coreInterval }
        guard menuVisible || enabled || ownsLowPower else { return nil }
        return policy.interval(temperature: sample.hottest, ownsLowPower: ownsLowPower,
                               menuVisible: menuVisible, lowPowerActive: lowPowerActive,
                               at: ProcessInfo.processInfo.systemUptime)
    }
    var pollTolerance: TimeInterval {
        ff_policy_tolerance(nextPollInterval ?? 0, menuVisible)
    }
    var lowPowerActive: Bool {
        preview ? settings?.bothOn == true : ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    var status: String {
        if !hardware.supported { return "Unsupported hardware" }
        if error != nil { return "Needs attention" }
        if sample.hottest == nil { return "Waiting for CPU sensors" }
        if ownsLowPower { return "Cooling down" }
        if let settings, !settings.bothOff { return "Low Power Mode · managed by you" }
        return enabled ? "Watching temperatures" : "Monitoring only"
    }

    init(preview: Bool = false) {
        self.preview = preview
        hardware = preview ? Hardware(model: "Mac16,12", name: "MacBook Air · M4", keys: ["Tp01"]) : .current()
    }

    private func apply(_ snapshot: ff_snapshot) {
        connected = true
        enabled = snapshot.enabled
        ownsLowPower = snapshot.owns
        settings = snapshot.profiles_valid ? PowerSettings(battery: snapshot.battery, charger: snapshot.charger) : nil
        coreInterval = snapshot.interval > 0 ? snapshot.interval : nil
        coreHold = snapshot.hold
        let message = CoreClient.text(snapshot.error)
        error = message.isEmpty ? nil : message
        let values = withUnsafeBytes(of: snapshot.values) { Array($0.bindMemory(to: Double.self)) }
        let keys = withUnsafeBytes(of: snapshot.keys) { Array($0) }
        var readings: [String: Double] = [:]
        for i in 0..<20 where values[i].isFinite {
            let key = String(decoding: keys[(i * 5)..<(i * 5 + 5)].prefix(while: { $0 != 0 }), as: UTF8.self)
            if !key.isEmpty { readings[key] = values[i] }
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
            apply(try await Task.detached { try CoreClient.request(visible ? FF_VISIBLE : FF_HIDDEN) }.value)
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
                apply(try await Task.detached { try CoreClient.request(disabling ? FF_PAUSE : FF_ENABLE) }.value)
            } catch { self.error = error.localizedDescription }
        }
    }

    func removePermission() {
        guard !busy, !preview, connected else { return }
        busy = true
        Task {
            defer { busy = false; schedule() }
            do {
                apply(try await Task.detached { try CoreClient.request(FF_PAUSE) }.value)
                guard !ownsLowPower, error == nil else { return }
                try await Task.detached { try PowerControl.revoke() }.value
            } catch { self.error = error.localizedDescription }
        }
    }

    func hideInterface() async -> Bool {
        guard !busy else { return false }
        if preview { return true }
        busy = true
        defer { busy = false }
        do {
            apply(try await Task.detached { try CoreClient.request(FF_HIDDEN) }.value)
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
            let snapshot = try await Task.detached { try CoreClient.request(FF_STOP) }.value
            apply(snapshot)
            if snapshot.stopped { return true }
        } catch { self.error = error.localizedDescription; connected = false }
        schedule()
        return false
    }
}
