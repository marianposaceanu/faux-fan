import AppKit

/// Settings-window checks: reading the persisted file, validating a draft, the
/// atomic whole-tuple save, the explicit repair, and the window's lifecycle.
///
/// Nothing here reads sensors, writes power settings, or touches preferences. The
/// settings file lives in a temporary directory supplied through the fixture-only
/// override, and the core socket is an explicit fixture path that nothing is
/// listening on, so no check can reach the real file or a live core.
@main
@MainActor
enum SettingsChecks {
    static var checks = 0
    static var failures = 0

    static func expect(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            print("FAIL: \(message)")
            failures += 1
        }
    }

    /// How long a check waits for work that must finish. Generous on purpose: it
    /// is a deadlock guard, not a timing assumption, so a loaded machine spends
    /// what it needs and only a hang reaches it.
    static let limit: TimeInterval = 30

    /// Drives the main run loop until a MainActor task finishes, the same way the
    /// window's own Save does when the user clicks it.
    static func finish(_ body: @escaping () async -> SettingsOutcome) -> SettingsOutcome {
        var outcome: SettingsOutcome?
        Task { outcome = await body() }
        guard settle("the monitor write finished", until: { outcome != nil }), let outcome else {
            return .notSaved("the write never finished")
        }
        return outcome
    }

    /// Waits for work to actually finish, rather than for a duration someone
    /// guessed. A store is in flight from the click until its `Task` completes,
    /// and on a loaded machine that outlasts any fixed wait: the checks that
    /// follow would then run against a half-done write — or, worse, change
    /// something the pending write still reads, turning it into a refusal that
    /// leaves the file exactly as the check had just broken it.
    @discardableResult
    static func settle(_ message: String, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !condition() {
            guard Date() < deadline else {
                expect(false, "timed out after \(limit)s waiting until \(message)")
                return false
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        checks += 1
        return true
    }

    /// A settling window for the checks that assert something did *not* happen,
    /// where there is no completion to wait for. Never used to wait for a write.
    static func drain(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Waits out a store the window started, whether or not one was started at
    /// all: a draft the window rejected never reaches the monitor, and reports
    /// its refusal before the click returns.
    static func settled(_ controller: SettingsWindowController, _ message: String) {
        settle(message, until: { !controller.savingHook })
    }

    static func stored() -> ThermalSettings? { SettingsStore.load().settings }

    static func fileText() -> String? { try? String(contentsOfFile: CoreConfig.path, encoding: .utf8) }

    static func rejects(_ draft: SettingsDraft, containing fragment: String, _ message: String) {
        do {
            _ = try draft.settings()
            expect(false, "accepted an invalid draft: \(message)")
        } catch {
            let text = (error as? CoreFailure)?.message ?? error.localizedDescription
            expect(text.contains(fragment), "\(message): expected \"\(fragment)\" in \"\(text)\"")
        }
    }

    // MARK: - Draft

    static func draftChecks() {
        expect((try? SettingsDraft().settings()) == .defaults, "an untouched draft is the compiled defaults")

        var draft = SettingsDraft()
        draft[.startCelsius] = "abc"
        rejects(draft, containing: "is not a number of °C", "letters are not a temperature")
        expect(draft[.startCelsius] == "abc", "a rejected draft keeps the text exactly as typed")
        expect(draft.offendingField() == .startCelsius, "the rejection names the field to put the cursor back in")

        draft[.startCelsius] = ""
        rejects(draft, containing: "needs a value", "an empty field is not a silent default")

        draft[.startCelsius] = "95"
        rejects(draft, containing: "between 40 and 90", "a value above the range is rejected, never clamped")
        draft[.startCelsius] = "39"
        rejects(draft, containing: "between 40 and 90", "a value below the range is rejected")
        draft[.startCelsius] = "39.9"
        rejects(draft, containing: "between 40 and 90", "a value just below the range is rejected too")
        draft = SettingsDraft()
        draft[.minimumHoldSeconds] = "601"
        rejects(draft, containing: "between 60 and 600", "the hold range is enforced from the window too")
        expect(draft.offendingField() == .minimumHoldSeconds, "the hold field owns its own rejection")

        // The pair, not one value: no single field is at fault.
        draft = SettingsDraft()
        draft[.recoveryCelsius] = "76"
        rejects(draft, containing: "at least 5°C below", "recovery must stay clear of arming")
        expect(draft.offendingField() == nil, "a cross-field problem belongs to the pair, not one field")

        draft = SettingsDraft()
        draft[.startCelsius] = " 79.5 "
        expect((try? draft.settings())?.startCelsius == 79.5, "fractional degrees and stray spaces are accepted")
        draft[.startCelsius] = "90"
        draft[.recoveryCelsius] = "85"
        expect((try? draft.settings())?.recoveryCelsius == 85, "exactly five degrees of separation is allowed")

        // The bottom of the range, where the separation rule has the least room.
        draft = SettingsDraft()
        draft[.startCelsius] = "40"
        draft[.recoveryCelsius] = "35"
        expect((try? draft.settings())
               == ThermalSettings(startCelsius: 40, recoveryCelsius: 35, minimumHoldSeconds: 120),
               "40°C is accepted as the lowest arming threshold, with recovery five degrees below it")
        draft[.recoveryCelsius] = "35.1"
        rejects(draft, containing: "at least 5°C below", "the separation still holds at the bottom of the range")
    }

    // MARK: - Store

    static func storeChecks() throws {
        // Nothing exists yet at all: revealing must not bring the folder or the
        // file into being just to have something to select.
        let untouched = CoreConfig.directory
        setenv("FF_CONFIG_DIRECTORY", untouched + "/never-created", 1)
        expect(SettingsStore.revealTarget() == nil, "with nothing on disk there is nothing to reveal")
        expect(!FileManager.default.fileExists(atPath: CoreConfig.directory), "revealing created a folder")
        setenv("FF_CONFIG_DIRECTORY", untouched, 1)

        let absent = SettingsStore.load()
        expect(!absent.present && absent.settings == .defaults, "no file yet means the built-in defaults")
        expect(SettingsStore.revealTarget()?.path == CoreConfig.directory,
               "before the first save, Reveal selects the folder the file will be created in")
        expect(!FileManager.default.fileExists(atPath: CoreConfig.path), "revealing did not create the file")

        let configured = ThermalSettings(startCelsius: 84, recoveryCelsius: 66, minimumHoldSeconds: 180)
        expect(try SettingsStore.save(configured) == configured, "a save returns what was stored")
        expect(stored() == configured, "all three values are written and read back")
        expect(SettingsStore.revealTarget()?.path == CoreConfig.path, "the saved file is what Reveal selects")

        // One atomic write of the whole tuple. Applied field by field, lowering
        // the start first would collide with the stored recovery and be rejected
        // halfway, leaving settings the user never asked for.
        let lowered = ThermalSettings(startCelsius: 60, recoveryCelsius: 55, minimumHoldSeconds: 60)
        do {
            _ = try CoreConfig.update { $0[.startCelsius] = 60 }
            expect(false, "a sequential per-field write of this tuple should have been rejected")
        } catch { checks += 1 }
        expect(stored() == configured, "the refused single-field write left the file alone")
        expect(try SettingsStore.save(lowered) == lowered, "the same tuple saves atomically in one write")
        expect(stored() == lowered, "the whole tuple landed")

        // An invalid tuple never reaches the file.
        let before = fileText()
        do {
            _ = try SettingsStore.save(ThermalSettings(startCelsius: 80, recoveryCelsius: 79, minimumHoldSeconds: 120))
            expect(false, "an invalid tuple was written")
        } catch { checks += 1 }
        expect(fileText() == before, "a rejected save did not modify the file")

        // A file that cannot be read is preserved and reported; only the explicit
        // repair replaces it.
        try "{ broken".write(toFile: CoreConfig.path, atomically: true, encoding: .utf8)
        let broken = SettingsStore.load()
        expect(broken.present && broken.settings == nil && broken.notice.contains("valid JSON"),
               "an unreadable file offers no settings and says why")
        do {
            _ = try SettingsStore.save(.defaults)
            expect(false, "a save silently replaced an unreadable file")
        } catch {
            let text = (error as? CoreFailure)?.message ?? error.localizedDescription
            expect(text.contains("valid JSON"), "the refusal explains the file, not the draft: \(text)")
        }
        expect(fileText() == "{ broken", "the unreadable file was preserved for the user to inspect")
        expect(try SettingsStore.restoreDefaults() == .defaults, "restoring defaults repairs a malformed file")
        expect(stored() == .defaults, "the repaired file holds the documented defaults")
    }

    // MARK: - Monitor

    static func monitorChecks(_ monitor: Monitor) throws {
        let configured = ThermalSettings(startCelsius: 86, recoveryCelsius: 64, minimumHoldSeconds: 90)
        let saved = finish { await monitor.saveSettings(configured) }
        // Nothing is listening on the fixture socket, which is a definite absence
        // of a core rather than an IPC failure.
        expect(saved == .savedCoreStopped, "a save with no core running reports exactly that (got \(saved))")
        expect(saved.savedFile && saved.inEffect && saved.problem == nil, "a stored file with no core is in effect")
        expect(saved.summary(path: CoreConfig.path).contains("not running"),
               "the summary distinguishes saving from applying")
        expect(stored() == configured, "the monitor wrote the tuple the window handed it")
        expect(monitor.error == nil, "a successful save does not put the menu into Needs attention")
        expect(!monitor.enabled && !monitor.ownsLowPower, "saving never enables automation or takes ownership")

        let refused = finish {
            await monitor.saveSettings(ThermalSettings(startCelsius: 70, recoveryCelsius: 69, minimumHoldSeconds: 120))
        }
        expect(!refused.savedFile && refused.problem?.contains("at least 5°C below") == true,
               "an invalid tuple is refused with its reason (got \(refused))")
        expect(refused.summary(path: CoreConfig.path).hasPrefix("Not saved."), "a refusal never reads as saved")
        expect(stored() == configured, "a refused save left the previous settings in place")

        monitor.busy = true
        let busy = finish { await monitor.saveSettings(.defaults) }
        expect(!busy.savedFile && busy.problem?.contains("busy") == true, "saving waits for an operation in flight")
        expect(stored() == configured, "a busy monitor wrote nothing")
        monitor.busy = false

        try "{ broken".write(toFile: CoreConfig.path, atomically: true, encoding: .utf8)
        let repaired = finish { await monitor.restoreDefaultSettings() }
        expect(repaired.savedFile && stored() == .defaults, "the explicit repair replaces an unreadable file")

        // Reported states stay distinguishable, so a save a live core did not pick
        // up is never presented as if it were running.
        expect(!SettingsOutcome.savedNotApplied("refused").inEffect,
               "a saved-but-unapplied result must not claim to be in effect")
        expect(SettingsOutcome.savedNotApplied("refused").savedFile, "the file was still written")
        expect(SettingsOutcome.savedAndApplied.summary(path: "/x").contains("running core"),
               "an applied save says the core took it")
    }

    // MARK: - Window

    static func windowChecks(_ monitor: Monitor) throws {
        _ = try SettingsStore.save(ThermalSettings(startCelsius: 84, recoveryCelsius: 66, minimumHoldSeconds: 180))

        // The app delegate's lazy creation: one instance, created on first use.
        var opened: SettingsWindowController?
        var closes = 0
        @discardableResult func present() -> SettingsWindowController {
            if opened == nil {
                opened = SettingsWindowController(monitor: monitor) {
                    closes += 1
                    opened = nil
                }
            }
            opened?.present()
            return opened!
        }
        present()
        let first = opened
        present()
        expect(first === opened, "opening Settings twice reuses the one window")
        guard let controller = opened, let window = controller.window else {
            expect(false, "the Settings window was not created")
            return
        }
        expect(window.title == "Faux Fan Settings", "the window carries a standard title")
        expect(window.styleMask.contains(.titled) && window.styleMask.contains(.closable),
               "a standard titled, closable window")
        expect(!window.isReleasedWhenClosed, "the owner releases the controller; AppKit must not free it first")
        expect(window.contentView?.subviews.isEmpty == false, "the window is built from real controls")
        expect(controller.pathTextHook == CoreConfig.path, "the window names the file it edits")

        expect(controller.editorHook(.startCelsius)?.stringValue == "84"
               && controller.editorHook(.recoveryCelsius)?.stringValue == "66"
               && controller.editorHook(.minimumHoldSeconds)?.stringValue == "180",
               "the window opens on the persisted settings")
        expect(controller.stepperHook(.startCelsius)?.doubleValue == 84, "the stepper follows the loaded value")
        expect(!controller.statusIsErrorHook && controller.statusTextHook.contains("saved settings"),
               "a readable file opens without an error")
        expect(controller.editorHook(.startCelsius)?.accessibilityLabel() == "start-celsius",
               "accessibility keeps the documented setting names")

        // The primary button says what it does, and it is the only one that
        // dismisses the window: Restore Defaults is a repair the user stays for.
        expect(controller.buttonsHook().contains { $0.title == "Save and Close" },
               "the primary button names both halves of what it does")
        expect(SettingsWindowController.closesAfterSave(.savedAndApplied, edited: false)
               && SettingsWindowController.closesAfterSave(.savedCoreStopped, edited: false),
               "a write that is in force closes the window")
        expect(!SettingsWindowController.closesAfterSave(.notSaved("refused"), edited: false)
               && !SettingsWindowController.closesAfterSave(.savedNotApplied("refused"), edited: false),
               "a refusal, and a save the running core did not apply, stay on screen")
        expect(!SettingsWindowController.closesAfterSave(.savedAndApplied, edited: true),
               "text typed during the write is never discarded by closing")

        // Ending editing is not saving. `NSTextField(string:)` sends its action
        // when editing merely ends, so with the editors wired to Save and Close
        // a Tab or a click into another row wrote the whole tuple and dismissed
        // the window under the user. The fixture drives the window's real field
        // editor, so these are the transitions AppKit itself performs.
        expect(controller.editorHook(.startCelsius)?.cell?.sendsActionOnEndEditing == false,
               "the end of editing must not be treated as a save")
        let untouched = fileText()
        func edit(_ field: ThermalSettings.Field, to text: String) -> NSTextView? {
            guard let editor = controller.editorHook(field) else { return nil }
            window.makeFirstResponder(editor)
            drain()
            guard let fieldEditor = window.firstResponder as? NSTextView else { return nil }
            fieldEditor.selectAll(nil)
            fieldEditor.insertText(text, replacementRange: fieldEditor.selectedRange())
            drain()
            return fieldEditor
        }
        if let fieldEditor = edit(.startCelsius, to: "82") {
            expect(controller.editorHook(.startCelsius)?.stringValue == "82", "the field editor typed into the row")
            fieldEditor.insertTab(nil)
            drain()
        } else {
            expect(false, "the start row did not begin editing")
        }
        expect(fileText() == untouched, "tabbing out of a field must not write the settings file")
        expect(closes == 0 && opened === controller && window.isVisible,
               "tabbing out of a field must not dismiss the window")
        expect(controller.editorHook(.startCelsius)?.stringValue == "82",
               "the typed text is kept across the focus change")
        // A click into another row: the same end of editing, without the key view loop.
        _ = edit(.recoveryCelsius, to: "64")
        window.makeFirstResponder(controller.editorHook(.minimumHoldSeconds))
        drain()
        expect(fileText() == untouched, "clicking into another row must not write the settings file")
        expect(closes == 0 && opened === controller && window.isVisible,
               "clicking into another row must not dismiss the window")
        expect(controller.editorHook(.recoveryCelsius)?.stringValue == "64", "that row keeps its typed text too")
        // Focus leaving the form entirely, as it does when the window resigns key.
        window.makeFirstResponder(nil)
        drain()
        expect(fileText() == untouched, "focus leaving the form must not write the settings file")
        expect(closes == 0 && opened === controller && window.isVisible,
               "focus leaving the form must not dismiss the window")

        // Validation: the draft survives, the file is untouched, and a window
        // that saved nothing must not dismiss itself.
        let before = fileText()
        controller.editorHook(.startCelsius)?.stringValue = "95"
        controller.saveHook()
        settled(controller, "the window finished with the out-of-range draft")
        expect(controller.statusIsErrorHook && controller.statusTextHook.contains("between 40 and 90"),
               "an out-of-range value is reported (got \(controller.statusTextHook))")
        expect(controller.editorHook(.startCelsius)?.stringValue == "95", "the rejected draft is retained as typed")
        expect(fileText() == before, "a rejected draft never reaches the file")
        expect(window.firstResponder !== window, "the cursor moves back to the offending field")
        expect(closes == 0 && opened === controller, "a rejected value keeps the window open to be corrected")

        controller.editorHook(.startCelsius)?.stringValue = "80"
        controller.editorHook(.recoveryCelsius)?.stringValue = "76"
        controller.saveHook()
        settled(controller, "the window finished with the rejected pair")
        expect(controller.statusIsErrorHook && controller.statusTextHook.contains("at least 5°C below"),
               "the cross-field rule is enforced in the window (got \(controller.statusTextHook))")
        expect(fileText() == before, "a rejected pair never reaches the file")
        expect(closes == 0 && opened === controller, "a rejected pair keeps the window open too")

        // A valid draft, with nothing listening on the fixture socket: stored
        // with no core to apply it is in force, so the window closes itself.
        controller.editorHook(.startCelsius)?.stringValue = "88"
        controller.editorHook(.recoveryCelsius)?.stringValue = "60"
        controller.editorHook(.minimumHoldSeconds)?.stringValue = "300"
        controller.saveHook()
        settled(controller, "the valid draft was written")
        expect(stored() == ThermalSettings(startCelsius: 88, recoveryCelsius: 60, minimumHoldSeconds: 300),
               "a valid draft is saved as one tuple")
        expect(!controller.statusIsErrorHook && controller.statusTextHook.contains("Saved"),
               "the outcome is reported (got \(controller.statusTextHook))")
        expect(controller.editorHook(.startCelsius)?.stringValue == "88", "the window shows what was stored")
        expect(closes == 1 && opened == nil && !window.isVisible,
               "a save that is in force dismisses the window and releases the controller")

        // Reopening reads the file again, so the saved values are what is shown.
        let reopened = present()
        expect(reopened !== controller, "the closed controller was released; reopening builds a new one")
        expect(reopened.editorHook(.startCelsius)?.stringValue == "88",
               "a reopened window starts from the persisted settings")

        // An unreadable file: reported, kept, and repaired only on request. The
        // repair leaves the window open on what it just wrote.
        try "{ broken".write(toFile: CoreConfig.path, atomically: true, encoding: .utf8)
        reopened.reload()
        expect(reopened.statusIsErrorHook && reopened.statusTextHook.contains("valid JSON")
               && reopened.statusTextHook.contains("Restore Defaults"),
               "a malformed file names the repair (got \(reopened.statusTextHook))")
        expect(fileText() == "{ broken", "opening the window never rewrites the file")
        let alert = SettingsWindowController.restoreAlert()
        expect(alert.buttons.map(\.title) == ["Restore Defaults", "Cancel"], "the repair is confirmed first")
        reopened.restoreDefaultsHook()
        settled(reopened, "the repair was written")
        expect(stored() == .defaults, "the confirmed repair writes the defaults")
        expect(reopened.editorHook(.startCelsius)?.stringValue == "80", "the window shows the repaired values")
        expect(closes == 1 && opened === reopened, "Restore Defaults stays open on what it just repaired")

        // The same repair, with the write still in flight when the check
        // resumes. A wait of a fixed length returns before it reaches the
        // monitor, and the busy flag the checks below set would then refuse it:
        // the malformed file would survive untouched, and the next save — which
        // reads the file before replacing it — would throw out of these checks
        // rather than fail one of them.
        try "{ broken".write(toFile: CoreConfig.path, atomically: true, encoding: .utf8)
        reopened.reload()
        reopened.restoreDefaultsHook(heldFor: 0.3)
        expect(reopened.savingHook, "the held repair is in flight")
        settled(reopened, "the held repair finished")
        expect(stored() == .defaults, "a repair still in flight is waited for, not missed")
        expect(!monitor.busy, "the repair released the monitor before the checks that claim it")

        func save() -> NSButton? { reopened.buttonsHook().first { $0.title == "Save and Close" } }
        func reset() -> NSButton? { reopened.buttonsHook().first { $0.title == "Restore Defaults…" } }

        // A background poll is over long before the window would report it, so it
        // must leave every control exactly as it was: no flash under the cursor.
        monitor.busy = true
        drain()
        expect(save()?.isEnabled == true && reset()?.isEnabled == true,
               "a poll shorter than the delay must not grey the buttons out")
        monitor.busy = false
        drain()
        expect(save()?.isEnabled == true, "the buttons never changed, so there is nothing to restore")

        // An operation that really does last blocks Save, the same rule the
        // menu's actions follow.
        monitor.busy = true
        drain(SettingsWindowController.busyDelaySeconds + 0.2)
        expect(save()?.isEnabled == false && reset()?.isEnabled == false,
               "Save waits for an operation in flight")
        monitor.busy = false
        drain()
        expect(save()?.isEnabled == true, "Save is available again once the core is idle")

        // A fast save: the editors stay usable throughout, text typed while the
        // write is in flight is kept, and a second click does not write again.
        // That newer text is also why this save does not close the window.
        _ = try SettingsStore.save(ThermalSettings(startCelsius: 84, recoveryCelsius: 66, minimumHoldSeconds: 180))
        reopened.reload()
        reopened.editorHook(.startCelsius)?.stringValue = "82"
        reopened.saveHook()
        expect(reopened.savingHook, "the save is in flight")
        expect(reopened.editorHook(.startCelsius)?.isEnabled == true
               && reopened.stepperHook(.startCelsius)?.isEnabled == true
               && save()?.isEnabled == true,
               "a save in flight must not disable the form under the user")
        // Typed after the click, while the write is running.
        reopened.editorHook(.minimumHoldSeconds)?.stringValue = "240"
        // A repeat click on the same in-flight save.
        reopened.editorHook(.recoveryCelsius)?.stringValue = "55"
        reopened.saveHook()
        settled(reopened, "the write that was in flight finished")
        expect(stored() == ThermalSettings(startCelsius: 82, recoveryCelsius: 66, minimumHoldSeconds: 180),
               "the click that was in flight is the only write (got \(String(describing: stored())))")
        expect(reopened.editorHook(.minimumHoldSeconds)?.stringValue == "240"
               && reopened.editorHook(.recoveryCelsius)?.stringValue == "55",
               "text typed during the save is kept, not replaced by the stored file")
        expect(reopened.editorHook(.startCelsius)?.stringValue == "82",
               "an untouched field shows what was stored")
        expect(!reopened.statusTextHook.contains("busy"),
               "a repeat click is ignored, not reported as a collision (got \(reopened.statusTextHook))")
        expect(!reopened.savingHook, "the window is idle again once the write finished")
        expect(closes == 1 && opened === reopened && reopened.window?.isVisible == true,
               "unsaved text typed during the write keeps the window open instead of discarding it")

        // The status area is sized up front, so reporting a result never moves
        // the path or the buttons underneath it.
        guard let reopenedWindow = reopened.window else {
            expect(false, "the reopened window was not created")
            return
        }
        func actionsOrigin() -> NSPoint {
            guard let button = save(), let content = reopenedWindow.contentView else { return .zero }
            content.layoutSubtreeIfNeeded()
            return content.convert(button.bounds, from: button).origin
        }
        func statusHeight() -> CGFloat {
            reopenedWindow.contentView?.layoutSubtreeIfNeeded()
            return reopened.statusFrameHook.height
        }
        reopened.reload()
        let restingOrigin = actionsOrigin()
        let restingHeight = statusHeight()
        reopened.editorHook(.startCelsius)?.stringValue = "95"
        reopened.saveHook()
        settled(reopened, "the rejection was reported")
        expect(reopened.statusIsErrorHook, "the rejection is reported")
        expect(actionsOrigin() == restingOrigin,
               "an error message must not move the buttons (\(actionsOrigin()) vs \(restingOrigin))")
        expect(statusHeight() == restingHeight,
               "a one-line error must not shrink the status area (\(statusHeight()) vs \(restingHeight))")
        if let editor = reopened.editorHook(.startCelsius) {
            reopened.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: editor))
        }
        expect(reopened.statusTextHook.isEmpty, "typing clears a result that no longer describes the fields")
        expect(actionsOrigin() == restingOrigin,
               "clearing the message must not move the buttons either (\(actionsOrigin()) vs \(restingOrigin))")
        expect(statusHeight() == restingHeight,
               "an empty status area keeps its reserved height (\(statusHeight()) vs \(restingHeight))")
        // The longest message this window shows, reported while it stays open:
        // the text typed during the write is what holds it there.
        reopened.editorHook(.startCelsius)?.stringValue = "84"
        reopened.saveHook()
        reopened.editorHook(.minimumHoldSeconds)?.stringValue = "200"
        settled(reopened, "the reported save finished")
        expect(!reopened.statusIsErrorHook && reopened.statusTextHook.contains("Saved"), "the save is reported")
        expect(statusHeight() == restingHeight,
               "the longest message fits the reserved height (\(statusHeight()) vs \(restingHeight))")
        expect(actionsOrigin() == restingOrigin,
               "a long success message must not move the buttons (\(actionsOrigin()) vs \(restingOrigin))")

        // Closing releases the window: the owner's reference is the only one.
        weak let released = reopened
        reopened.close()
        drain()
        expect(closes == 2 && opened == nil, "closing the window releases the controller")
        expect(released == nil || !(released?.window?.isVisible ?? false),
               "a closed Settings window keeps nothing on screen")
        present()
        expect(opened != nil && opened !== first, "reopening creates a fresh window")
        opened?.close()
        drain()

        // Return in a field is still a deliberate submit — the one keyboard path
        // that saves, and it closes the window exactly as the button does.
        _ = try SettingsStore.save(ThermalSettings(startCelsius: 84, recoveryCelsius: 66, minimumHoldSeconds: 180))
        let submitting = present()
        guard let submittingWindow = submitting.window else {
            expect(false, "the window for the Return check was not created")
            return
        }
        submittingWindow.makeFirstResponder(submitting.editorHook(.startCelsius))
        drain()
        if let fieldEditor = submittingWindow.firstResponder as? NSTextView {
            fieldEditor.selectAll(nil)
            fieldEditor.insertText("78", replacementRange: fieldEditor.selectedRange())
            fieldEditor.insertNewline(nil)
            settled(submitting, "the draft submitted with Return was written")
        } else {
            expect(false, "the start row did not begin editing for the Return check")
        }
        expect(stored() == ThermalSettings(startCelsius: 78, recoveryCelsius: 66, minimumHoldSeconds: 180),
               "Return in a field saves the draft (got \(String(describing: stored())))")
        expect(opened == nil && !submittingWindow.isVisible,
               "a save in force submitted with Return dismisses the window too")
    }

    // MARK: - Screenshots

    /// Window-only capture of the real AppKit rendering, so a change can be
    /// inspected without recording the screen or any other window.
    /// `settle` runs the run loop first; a capture of a write in flight must not,
    /// or the write it is meant to show would finish before the bitmap is taken.
    static func capture(_ controller: SettingsWindowController, to file: String, settle: Bool = true) {
        guard let window = controller.window, let frame = window.contentView?.superview else { return }
        window.orderFront(nil)
        if settle { drain() }
        frame.display()
        guard let representation = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: file))
        print("wrote \(file)")
    }

    static func screenshots(_ monitor: Monitor, into directory: String) throws {
        _ = try SettingsStore.save(.defaults)
        let controller = SettingsWindowController(monitor: monitor)
        controller.present()
        capture(controller, to: directory + "/settings-default.png")
        // The three states a save passes through: before the click, with the
        // write in flight, and with the result reported.
        controller.editorHook(.startCelsius)?.stringValue = "82"
        capture(controller, to: directory + "/settings-before-save.png")
        controller.saveHook()
        capture(controller, to: directory + "/settings-saving.png", settle: false)
        // Typed while the write was in flight. That text was never saved, so the
        // window keeps it and stays open — the one state in which a completed
        // save is still on screen, since Save and Close otherwise dismisses it.
        controller.editorHook(.minimumHoldSeconds)?.stringValue = "240"
        drain()
        capture(controller, to: directory + "/settings-saved.png")
        // Editing that merely ended: typed into the start row through the real
        // field editor, then tabbed out. The window is still open, the text is
        // still there, and nothing was saved.
        _ = try SettingsStore.save(.defaults)
        controller.reload()
        controller.window?.makeFirstResponder(controller.editorHook(.startCelsius))
        drain()
        if let fieldEditor = controller.window?.firstResponder as? NSTextView {
            fieldEditor.selectAll(nil)
            fieldEditor.insertText("40", replacementRange: fieldEditor.selectedRange())
            drain()
            fieldEditor.insertTab(nil)
        }
        capture(controller, to: directory + "/settings-focus-moved.png")
        controller.reload()
        // An operation long enough for the window to report it.
        monitor.busy = true
        drain(SettingsWindowController.busyDelaySeconds + 0.2)
        capture(controller, to: directory + "/settings-busy.png")
        monitor.busy = false
        drain()
        controller.editorHook(.startCelsius)?.stringValue = "95"
        controller.saveHook()
        drain()
        capture(controller, to: directory + "/settings-invalid.png")
        controller.close()
    }

    static func main() {
        let arguments = CommandLine.arguments
        // The same fixture contract the other UI checks use: an explicit socket
        // nothing is listening on, so a real core can never be contacted.
        guard let index = arguments.firstIndex(of: "--preview-core-socket"), arguments.indices.contains(index + 1)
        else {
            print("FAIL: these checks require an explicit fixture socket (--preview-core-socket <path>)")
            exit(1)
        }
        precondition(!FileManager.default.fileExists(atPath: arguments[index + 1]),
                     "the fixture socket must be a path nothing is listening on")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ff-settings-checks-\(getpid())").path
        setenv("FF_CONFIG_DIRECTORY", directory, 1)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        precondition(CoreConfig.directory == directory,
                     "the fixture override is required; these checks must never touch Application Support")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let monitor = Monitor()
        if let screenshot = arguments.firstIndex(of: "--screenshot"), arguments.indices.contains(screenshot + 1) {
            do { try screenshots(monitor, into: arguments[screenshot + 1]) } catch {
                print("FAIL: the screenshots threw: \((error as? CoreFailure)?.message ?? error.localizedDescription)")
                exit(1)
            }
            return
        }
        do {
            draftChecks()
            try storeChecks()
            try monitorChecks(monitor)
            try windowChecks(monitor)
        } catch {
            // A throw out of a check is a failure to report, not a trap. Letting
            // it reach the top level aborts the process, and everything printed
            // so far is still buffered: the run reports only the trap, without
            // the FAIL lines that say which check went wrong first.
            print("FAIL: a check threw: \((error as? CoreFailure)?.message ?? error.localizedDescription)")
            failures += 1
        }
        print(failures == 0
            ? "Passed \(checks) settings window checks. No power settings changed."
            : "\(failures) settings window checks failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
