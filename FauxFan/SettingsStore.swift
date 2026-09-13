import Foundation

/// The settings half of the UI, deliberately kept out of AppKit so a fixture can
/// check reading, validating, saving and repairing without opening a window.
///
/// `Core/CoreConfig.swift` stays the single source of truth for where the file
/// lives, how it is encoded, which values are legal, the exclusive lock, and the
/// atomic write. Nothing here parses JSON, restates a bound, or writes the file
/// itself; the window only ever edits a draft and hands the whole tuple back.
enum SettingsStore {
    /// What the file holds right now. `settings` is nil when the file exists but
    /// could not be trusted — the window then shows the notice and offers the
    /// explicit repair rather than quietly overwriting a hand edit.
    static func load() -> CoreConfig.Loaded { CoreConfig.load() }

    /// Writes all three values in one locked, atomic replacement. A sequence of
    /// single-field writes could leave the file in a combination the user never
    /// asked for — a lowered `start-celsius` briefly closer than 5°C to the old
    /// `recovery-celsius` — and would be rejected halfway through.
    ///
    /// `update` reads what is stored first, so a file that cannot be decoded is
    /// preserved and reported instead of being replaced by the draft.
    @discardableResult static func save(_ settings: ThermalSettings) throws -> ThermalSettings {
        try CoreConfig.update { $0 = settings }
    }

    /// The one operation that needs nothing from the existing file, so it repairs
    /// a malformed hand edit. Deliberately explicit: saving never does this.
    @discardableResult static func restoreDefaults() throws -> ThermalSettings {
        try CoreConfig.replace(.defaults)
    }

    /// The file when it exists, otherwise the folder that would contain it.
    /// Never creates either: revealing settings must not have a side effect.
    static func revealTarget() -> URL? {
        guard !CoreConfig.path.isEmpty else { return nil }
        let manager = FileManager.default
        if manager.fileExists(atPath: CoreConfig.path) { return URL(fileURLWithPath: CoreConfig.path) }
        var directory: ObjCBool = false
        guard manager.fileExists(atPath: CoreConfig.directory, isDirectory: &directory), directory.boolValue
        else { return nil }
        return URL(fileURLWithPath: CoreConfig.directory)
    }
}

/// The text the user is editing, before it is known to be valid. Kept as typed so
/// a rejected value is never silently corrected, rounded, or reverted under the
/// cursor: the draft survives a failed save exactly as it was entered.
struct SettingsDraft: Equatable {
    private var text: [ThermalSettings.Field: String]

    init(_ settings: ThermalSettings = .defaults) {
        text = [:]
        for field in ThermalSettings.Field.allCases {
            text[field] = ThermalSettings.number(settings[field])
        }
    }

    subscript(field: ThermalSettings.Field) -> String {
        get { text[field] ?? "" }
        set { text[field] = newValue }
    }

    /// Validates the whole tuple at once and in the documented order — each field
    /// against its own range, then the cross-field separation — reusing the same
    /// messages the CLI and the settings file produce. Values are rejected, never
    /// clamped, so the first problem is reported with the field that caused it.
    func settings() throws -> ThermalSettings {
        var settings = ThermalSettings.defaults
        for field in ThermalSettings.Field.allCases {
            let raw = self[field].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { throw CoreFailure("\(field.rawValue) needs a value in \(field.unit).") }
            guard let value = Double(raw), value.isFinite else {
                throw CoreFailure("\"\(raw)\" is not a number of \(field.unit).")
            }
            if let problem = ThermalSettings.problem(field, value) { throw CoreFailure(problem) }
            settings[field] = value
        }
        if let problem = settings.crossFieldProblem { throw CoreFailure(problem) }
        return settings
    }

    /// The field a rejection belongs to, so the window can put the cursor back in
    /// it. Nil when the problem is the pair rather than one value.
    func offendingField() -> ThermalSettings.Field? {
        for field in ThermalSettings.Field.allCases {
            let raw = self[field].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = Double(raw), value.isFinite else { return field }
            if ThermalSettings.problem(field, value) != nil { return field }
        }
        return nil
    }
}

/// Writing the file and applying it to a running core are two different results,
/// and are reported as such: a save the live core did not pick up must never be
/// presented as if it were in effect.
enum SettingsOutcome: Equatable {
    /// Nothing was written. The file on disk is exactly as it was.
    case notSaved(String)
    /// Written; nothing is listening, so there is nothing to apply it to.
    case savedCoreStopped
    /// Written, but the core that is running is still using its previous values.
    case savedNotApplied(String)
    /// Written and re-read by the running core.
    case savedAndApplied

    var savedFile: Bool {
        if case .notSaved = self { return false }
        return true
    }

    /// True only when the settings in the file are the ones actually in force.
    var inEffect: Bool { self == .savedAndApplied || self == .savedCoreStopped }

    var problem: String? {
        switch self {
        case .notSaved(let message), .savedNotApplied(let message): return message
        case .savedCoreStopped, .savedAndApplied: return nil
        }
    }

    func summary(path: String) -> String {
        switch self {
        case .notSaved(let message): return "Not saved. \(message)"
        case .savedCoreStopped:
            return "Saved to \(path). The core is not running; it reads these settings when it next starts."
        case .savedNotApplied(let message):
            return "Saved to \(path), but the running core did not apply it: \(message)"
        case .savedAndApplied: return "Saved and applied. The running core is using these settings."
        }
    }
}
