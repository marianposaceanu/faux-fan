import AppKit
import Combine

/// The standard macOS Settings window: one titled, closable `NSWindow` built from
/// stock controls — `NSGridView`, `NSTextField`, `NSStepper`, `NSButton` — so it
/// inherits the system's metrics, appearance, focus ring and accessibility. There
/// are no hosted SwiftUI views, custom drawing, or hardcoded window coordinates.
///
/// It is created when the user first opens it and released when it closes, so the
/// headless core and an idle UI carry none of its cost, and it never polls: the
/// file is read when the window is shown, and the running core's effective values
/// arrive with the reply to the save it just made.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let monitor: Monitor
    private let onClose: () -> Void
    private var draft = SettingsDraft()
    private var editors: [ThermalSettings.Field: NSTextField] = [:]
    private var steppers: [ThermalSettings.Field: NSStepper] = [:]
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let saveButton = NSButton(title: "Save and Close", target: nil, action: nil)
    private let resetButton = NSButton(title: "Restore Defaults…", target: nil, action: nil)
    private let revealButton = NSButton(title: "Reveal Settings File", target: nil, action: nil)
    private var saving = false
    /// What the buttons currently reflect. Kept apart from the actual busy state
    /// so an operation that finishes quickly never changes the window at all.
    private var showingBusy = false
    private var busyDelay: Timer?
    private var busyObservation: AnyCancellable?
    /// How long an operation has to last before the window reports it. A save
    /// against a local file, and every background poll, finishes well inside it.
    static let busyDelaySeconds: TimeInterval = 0.4

    init(monitor: Monitor, onClose: @escaping () -> Void = {}) {
        self.monitor = monitor
        self.onClose = onClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 260),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Faux Fan Settings"
        // The controller's owner drops its reference in windowWillClose; AppKit
        // must not free the window underneath that.
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let content = build()
        window.contentView = content
        // Lay out once so the window is sized by what the controls actually need,
        // including the stack's margins, rather than by a guessed content rect.
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
        window.center()
        reload()
        // A menu-close poll may still be running when Settings opens. Observe
        // completion rather than leaving Save disabled until the window reopens.
        busyObservation = monitor.$busy.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.updateEnabled()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used; this window is built in code") }

    // MARK: - Layout

    private func build() -> NSView {
        let grid = NSGridView(views: ThermalSettings.Field.allCases.map { row($0) })
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 3).xPlacement = .leading

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Room for the longest message this window shows is reserved up front, so
        // a result appearing, changing or being cleared never moves the path and
        // the buttons underneath it.
        let line = ceil((statusLabel.font ?? .systemFont(ofSize: NSFont.smallSystemFontSize)).boundingRectForFont.height)
        statusLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: line * 3).isActive = true
        pathLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        resetButton.target = self
        resetButton.action = #selector(restoreDefaults)
        revealButton.target = self
        revealButton.action = #selector(reveal)
        for button in [saveButton, resetButton, revealButton] { button.bezelStyle = .rounded }

        let actions = NSStackView(views: [resetButton, revealButton, NSView(), saveButton])
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.distribution = .fill

        let separator = NSBox()
        separator.boxType = .separator

        let content = NSStackView(views: [grid, separator, statusLabel, pathLabel, actions])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        content.setHuggingPriority(.defaultLow, for: .horizontal)
        // A leading-aligned stack lets a wide row overhang its trailing margin,
        // so the window's own width is what keeps the hints inside it.
        content.widthAnchor.constraint(greaterThanOrEqualTo: grid.widthAnchor, constant: 40).isActive = true
        actions.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40).isActive = true
        statusLabel.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40).isActive = true
        pathLabel.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -40).isActive = true
        return content
    }

    private func row(_ field: ThermalSettings.Field) -> [NSView] {
        let label = NSTextField(labelWithString: Self.title(field) + ":")
        let editor = NSTextField(string: "")
        editor.alignment = .right
        editor.delegate = self
        editor.target = self
        editor.action = #selector(save)
        // `NSTextField(string:)` also sends that action when editing merely ends,
        // so tabbing or clicking into another field would save the whole tuple and
        // dismiss the window under the user. Saving stays deliberate: Return in a
        // field, or the Save and Close button.
        editor.cell?.sendsActionOnEndEditing = false
        editor.setAccessibilityLabel(field.rawValue)
        editor.widthAnchor.constraint(equalToConstant: 64).isActive = true
        editors[field] = editor

        // A convenience only: typed text stays authoritative, so a value outside
        // the range is reported rather than quietly pulled back inside it.
        let stepper = NSStepper()
        stepper.minValue = field.range.lowerBound
        stepper.maxValue = field.range.upperBound
        stepper.increment = field == .minimumHoldSeconds ? 10 : 1
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(step(_:))
        stepper.tag = ThermalSettings.Field.allCases.firstIndex(of: field) ?? 0
        stepper.setAccessibilityLabel(field.rawValue + " stepper")
        steppers[field] = stepper

        let hint = NSTextField(labelWithString: Self.hint(field))
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        return [label, editor, stepper, hint]
    }

    /// Sentence-case names for the window; the file and the CLI keep the
    /// `start-celsius` vocabulary, which the accessibility labels preserve.
    static func title(_ field: ThermalSettings.Field) -> String {
        switch field {
        case .startCelsius: return "Start cooling above"
        case .recoveryCelsius: return "Recover below"
        case .minimumHoldSeconds: return "Minimum cooling period"
        }
    }

    static func hint(_ field: ThermalSettings.Field) -> String {
        let range = "\(ThermalSettings.number(field.range.lowerBound))–"
            + "\(ThermalSettings.number(field.range.upperBound)) \(field.unit)"
        switch field {
        case .startCelsius:
            return "\(range) · \(ThermalSettings.number(ThermalSettings.immediateCelsius))°C always cools"
        case .recoveryCelsius:
            return "\(range) · at least \(ThermalSettings.number(ThermalSettings.separation))°C below the start"
        case .minimumHoldSeconds: return range
        }
    }

    // MARK: - State

    /// Reads the persisted file. A file that cannot be trusted is reported with
    /// its own notice and left untouched: only the explicit Restore Defaults
    /// replaces it, so a hand edit is never lost to a save that guessed.
    func reload() {
        let loaded = SettingsStore.load()
        if let settings = loaded.settings {
            draft = SettingsDraft(settings)
            show(loaded.present
                ? "These are the saved settings."
                : "No settings file yet. These are the built-in defaults.", error: false)
        } else {
            // Keep the core's effective values as the starting draft, so the
            // window still shows what is running while the file is broken.
            draft = SettingsDraft(monitor.thermalSettings)
            show(loaded.notice + " Choose Restore Defaults to replace it.", error: true)
        }
        fill()
        pathLabel.stringValue = CoreConfig.path.isEmpty
            ? "This build has no settings file location." : CoreConfig.path
        pathLabel.toolTip = pathLabel.stringValue
        updateEnabled()
    }

    /// Only a control whose value actually differs is written to: an identical
    /// assignment still redraws the field and drops what is being edited in it.
    private func fill() {
        for field in ThermalSettings.Field.allCases {
            let text = draft[field]
            if let editor = editors[field], editor.stringValue != text { editor.stringValue = text }
            let value = Double(text) ?? field.range.lowerBound
            if let stepper = steppers[field], stepper.doubleValue != value { stepper.doubleValue = value }
        }
    }

    private func currentText() -> [ThermalSettings.Field: String] {
        var text: [ThermalSettings.Field: String] = [:]
        for field in ThermalSettings.Field.allCases {
            text[field] = editors[field]?.stringValue ?? draft[field]
        }
        return text
    }

    private func read() {
        for field in ThermalSettings.Field.allCases {
            draft[field] = editors[field]?.stringValue ?? draft[field]
        }
    }

    private func show(_ message: String, error: Bool) {
        statusLabel.stringValue = message
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    /// Saving competes with a poll or a transition for the same core, so it
    /// follows the same busy state the menu's actions do — but only once that
    /// state has lasted long enough to be worth showing. A save that returns in
    /// milliseconds, or a background poll, leaves the window exactly as it is
    /// instead of greying the buttons out and restoring them under the cursor.
    /// A repeat click is refused by `store` itself, not by the disabled state.
    ///
    /// The editors are never disabled: text typed while a write is in flight is
    /// the user's, and it is kept.
    private func updateEnabled() {
        if revealButton.isEnabled != (SettingsStore.revealTarget() != nil) {
            revealButton.isEnabled = !revealButton.isEnabled
        }
        reflectBusy()
        let blocked = saving || monitor.busy
        guard blocked != showingBusy else { return }
        guard blocked else {
            busyDelay?.invalidate()
            busyDelay = nil
            showingBusy = false
            reflectBusy()
            return
        }
        guard busyDelay == nil else { return }
        let timer = Timer(timeInterval: Self.busyDelaySeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.busyDelay = nil
                guard self.saving || self.monitor.busy else { return }
                self.showingBusy = true
                self.reflectBusy()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        busyDelay = timer
    }

    private func reflectBusy() {
        let enabled = !showingBusy && !CoreConfig.path.isEmpty
        if saveButton.isEnabled != enabled { saveButton.isEnabled = enabled }
        if resetButton.isEnabled != enabled { resetButton.isEnabled = enabled }
    }

    /// Shows the window, re-reading the file only when it was not already open so
    /// a draft in progress is never replaced under the user.
    func present() {
        if window?.isVisible != true { reload() }
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Actions

    @objc private func step(_ sender: NSStepper) {
        let fields = ThermalSettings.Field.allCases
        guard fields.indices.contains(sender.tag) else { return }
        let field = fields[sender.tag]
        draft[field] = ThermalSettings.number(sender.doubleValue)
        editors[field]?.stringValue = draft[field]
    }

    @objc private func save() {
        read()
        let settings: ThermalSettings
        do { settings = try draft.settings() } catch {
            // The draft is kept exactly as typed; only the cursor moves.
            show((error as? CoreFailure)?.message ?? error.localizedDescription, error: true)
            if let field = draft.offendingField() { window?.makeFirstResponder(editors[field]) }
            return
        }
        store(closeWhenInEffect: true) { await self.monitor.saveSettings(settings) }
    }

    /// Replacing a file the user may have edited by hand is confirmed first.
    /// Built separately from the click so a fixture can check its wording and its
    /// safe default without running a modal.
    static func restoreAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Restore the default settings?"
        alert.informativeText =
            "The settings file is replaced with \(ThermalSettings.number(ThermalSettings.defaults.startCelsius))°C, "
            + "\(ThermalSettings.number(ThermalSettings.defaults.recoveryCelsius))°C and "
            + "\(ThermalSettings.number(ThermalSettings.defaults.minimumHoldSeconds)) seconds. "
            + "This also repairs a settings file that cannot be read."
        alert.addButton(withTitle: "Restore Defaults")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    @objc private func restoreDefaults() {
        guard Self.restoreAlert().runModal() == .alertFirstButtonReturn else { return }
        store { await self.monitor.restoreDefaultSettings() }
    }

    @objc private func reveal() {
        guard let target = SettingsStore.revealTarget() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// `closeWhenInEffect` is what Save and Close means: the window dismisses
    /// itself only once the write is known to be in force — read back by the
    /// running core, or stored with no core to read it. Everything else keeps it
    /// open with the reason on screen: a refusal, a save the running core did not
    /// apply, and Restore Defaults, which is a repair the user stays to look at.
    private func store(closeWhenInEffect: Bool = false, _ write: @escaping () async -> SettingsOutcome) {
        // A second click while the first write is in flight is the same click:
        // it must not write the file again.
        guard !saving else { return }
        saving = true
        updateEnabled()
        let submitted = currentText()
        Task {
            let outcome = await write()
            saving = false
            // A written file becomes the draft, so the window shows what is
            // stored; a refused write leaves the typed values alone.
            var edited = false
            if outcome.savedFile, let stored = SettingsStore.load().settings {
                edited = adopt(stored, keeping: submitted)
            }
            show(outcome.summary(path: CoreConfig.path), error: outcome.problem != nil)
            updateEnabled()
            if closeWhenInEffect && Self.closesAfterSave(outcome, edited: edited) { window?.close() }
        }
    }

    /// Save and Close dismisses the window only for a write that is actually in
    /// force — read back by the running core, or stored with no core to read it.
    /// A refusal and a save the running core did not apply both stay on screen
    /// with their reason, and so does text typed while the write was in flight:
    /// it was never saved, so closing would discard it without saying so.
    /// Separate from the click so the rule can be checked without a live core.
    static func closesAfterSave(_ outcome: SettingsOutcome, edited: Bool) -> Bool {
        outcome.inEffect && !edited
    }

    /// Shows what was stored, except in a field the user typed in while the write
    /// was in flight: that text is newer than the file and stays as they left it.
    /// Returns whether any field was left holding such unsaved text.
    @discardableResult
    private func adopt(_ stored: ThermalSettings, keeping submitted: [ThermalSettings.Field: String]) -> Bool {
        let saved = SettingsDraft(stored)
        var edited = false
        for field in ThermalSettings.Field.allCases {
            let current = editors[field]?.stringValue ?? draft[field]
            if current != submitted[field] { edited = true }
            draft[field] = current == submitted[field] ? saved[field] : current
        }
        fill()
        return edited
    }

    // MARK: - Lifecycle

    func windowWillClose(_ notification: Notification) {
        busyDelay?.invalidate()
        busyDelay = nil
        // The owner drops its only strong reference here: a closed Settings
        // window keeps no timers, observers, or memory behind.
        onClose()
    }

    #if CORE_READ_ONLY || CORE_TESTING
        /// Fixture-only access to the rendered state, so the window's reading,
        /// validation and busy rules can be checked without a user clicking.
        var statusTextHook: String { statusLabel.stringValue }
        var statusIsErrorHook: Bool { statusLabel.textColor == .systemRed }
        var pathTextHook: String { pathLabel.stringValue }
        func editorHook(_ field: ThermalSettings.Field) -> NSTextField? { editors[field] }
        func stepperHook(_ field: ThermalSettings.Field) -> NSStepper? { steppers[field] }
        func buttonsHook() -> [NSButton] { [resetButton, revealButton, saveButton] }
        var savingHook: Bool { saving }
        var statusFrameHook: NSRect { statusLabel.frame }
        func saveHook() { save() }
        func restoreDefaultsHook() { store { await self.monitor.restoreDefaultSettings() } }
        /// The same repair, with the write held before it reaches the monitor.
        /// A store is in flight from the moment the click returns, but a loaded
        /// machine can leave it that way for longer than any fixed wait, so this
        /// makes that window explicit instead of leaving it to the scheduler.
        func restoreDefaultsHook(heldFor delay: TimeInterval) {
            store {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                return await self.monitor.restoreDefaultSettings()
            }
        }
    #endif
}

extension SettingsWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        read()
        if let editor = notification.object as? NSTextField,
            let field = editors.first(where: { $0.value === editor })?.key,
            let value = Double(draft[field]), value.isFinite
        {
            steppers[field]?.doubleValue = value
        }
        // The previous result described values that are no longer on screen.
        if !statusLabel.stringValue.isEmpty { show("", error: false) }
    }
}
