# Faux Fan

A tiny, dependency-free macOS cooling utility for fanless Apple Silicon MacBook Airs. An optional menu-bar snowflake — badged with a small pause mark while automation is paused — opens live CPU temperatures, power profiles, automation status, and a per-sensor submenu. A separate unprivileged Swift core keeps working when the UI exits, and the same core binary is the command-line interface. Three thermal settings live in one human-readable JSON file shared by the core, the CLI, and the UI. No Dock icon, accounts, Internet access, analytics, or root daemon.

The UI uses standard AppKit `NSStatusItem`, `NSMenu`, and `NSMenuItem` components, plus a standard `NSWindow` Settings window built from stock `NSGridView`, `NSTextField`, `NSStepper`, and `NSButton` controls, inheriting Tahoe's native appearance and screen-aware menu positioning. There are no SwiftUI hosting views, custom popovers, charts, or custom window coordinates. Open menus show completed samples without flashing an intermediate busy state, and unchanged menu items are not invalidated. Hidden menus incur no UI-refresh work.

## Install with Homebrew

On a supported Apple silicon MacBook Air running macOS 26 or later, install the current Command Line Tools. Homebrew compiles the app and its core locally.

```sh
brew install marianposaceanu/tap/faux-fan
faux-fan
```

The launcher opens the menu bar app. Installation leaves power settings unchanged. Enable automatic cooling from the snowflake menu if you want it. For the CLI examples, use `core="$(brew --prefix marianposaceanu/tap/faux-fan)/libexec/Faux Fan.app/Contents/MacOS/faux-fan-core"`. Choose **Stop cooling & quit** before upgrading.

## Architecture

```diagram
    ┌────────────────────────────┐     ┌────────────────────────────┐
    │ Optional Swift/AppKit UI   │     │ faux-fan-core <command>    │
    │ Menu bar, no Dock icon     │     │ Same binary, client only   │
    │ Hide icon → UI exits       │     │ status · enable · config   │
    └─────────────┬──────────────┘     └─────────────┬──────────────┘
                  ▲                                  ▲
                  │   Same-user Unix socket          │
                  ▼   (versioned, peer UID checked)  ▼
    ┌─────────────┴──────────────────────────────────┴──────────────┐
    │ Detached Swift core · thermal policy + ownership · headless   │
    │ The only authority on effective settings                      │
    └──────┬───────────────────┬───────────────────┬────────────────┘
           │ read              │ read              │ write (sudo)
           ▼                   ▼                   ▼
  ┌───────────────────┐ ┌───────────────────┐ ┌───────────────────┐
  │ AppleSMC          │ │ Power profiles    │ │ Narrow sudo rule  │
  │ Read CPU temps    │ │ Read preferences  │ │ pmset LPM 0 / 1   │
  └───────────────────┘ └───────────────────┘ └───────────────────┘
           ▲
           │  read at startup and on an explicit reload
  ┌────────┴──────────────────────────────────────────┐
  │ ~/Library/Application Support/Faux Fan/config.json │
  │ Human-readable, atomic writes, one file lock       │
  └───────────────────────────────────────────────────┘
```

Box-and-arrow style inspired by [ASCII Diagrams](https://asciidiagrams.github.io/). Only the two authorized `pmset` writes run with elevated privileges; neither the UI nor core runs as root.

[Contributing & Conventional Commits](CONTRIBUTING.md) · [Release process](RELEASING.md) · [CI](https://github.com/marianposaceanu/faux-fan/actions/workflows/ci.yml)

## Run

1. Open `FauxFan.xcodeproj` in Xcode 26 or newer.
2. Select **FauxFan → My Mac** and Run (⌘R). Requires macOS 26 (Tahoe) or newer and Apple Silicon. Xcode builds the UI and bundled Swift core using the project's configured signing identity.
3. Click the snowflake in the menu bar. Monitoring starts immediately.
4. Choose **Enable automatic cooling**, review the permission explanation, and authorize once with an administrator account. Subsequent launches remember the automation setting.

For another developer account, select your own signing team in Xcode. CI builds without signing credentials. Downloadable releases, when available, are in the project's [Releases](https://github.com/marianposaceanu/faux-fan/releases); check their signing/notarization status before installing.

Command-line build (does not change your selected Xcode):

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project FauxFan.xcodeproj -scheme FauxFan \
  -configuration Release -derivedDataPath .build build
open '.build/Build/Products/Release/Faux Fan.app'
```

## Command line

The bundled core doubles as the command-line interface. It is a **client, not a second controller**: every command is one of the existing socket requests, so the core remains the only process that reads sensors, decides transitions, or runs `pmset`. The CLI never starts its own polling loop and never issues `pmset` itself.

```sh
core="/Applications/Faux Fan.app/Contents/MacOS/faux-fan-core"   # or .build/.../Faux Fan.app/...
"$core" --help
"$core" status
"$core" enable
"$core" pause
"$core" stop
"$core" config show
"$core" config set start-celsius 84
"$core" config reset
"$core" config reload
"$core" config path
```

| Command | Effect |
| --- | --- |
| `status` | Read-only. Reports the running core's state and never starts anything. A core that is not running is reported as such, not as a failure. |
| `enable` | Enables automation, starting the background core first if it is not running. Cooling still begins only when the CPU actually crosses the threshold. |
| `pause` | Pauses automation and restores Low Power Mode only if Faux Fan owns the cycle. The core keeps running. |
| `stop` | Pauses and restores as above, then stops the core. A failed restore refuses to stop and reports why, exactly like **Stop cooling & quit**. |
| `config show` | Effective settings, the file's values, and anything staged for the next cooling cycle. |
| `config set <name> <value>` | Validates and saves one setting, then asks a running core to re-read. Saving and applying are reported separately: if the file was written but a running core did not apply it, the command fails and says so. |
| `config reset` | Writes the three defaults, replacing the file whatever state it is in — this is how a malformed hand edit is repaired. |
| `config reload` | Re-reads the file after a hand edit. |
| `config path` | Prints the settings file path. |

`--help` documents all of this, including the reload requirement. `--json` produces machine-readable output for `status`, `config show`, and the transitions. Exit codes are **0** for success — including a reported *not running* — **1** when the command failed, and **2** for a wrong command line. The existing launch contract is unchanged: no arguments runs the core in the foreground, `--daemon` spawns a detached core, and `--serve` is the detached child.

`enable` is the only command that may launch a core. `status` and every `config` command work offline, do not enable automation, and never touch the ownership journal or the sudoers permission.

Only a **definite absence of a listener** — no socket file, or a connection refused by a socket a crashed core left behind — is reported as *not running*. A socket that is present but times out, fails the peer-UID check, or answers short may belong to a live core that is still cooling, so those commands **fail with a non-zero exit code** rather than report a stop that never happened.

## Settings

Three thermal values are configurable. Everything else — the arming debounce, the recovery window, every polling cadence, the rebound doubling, and the ownership protections — stays automatic, so a settings file cannot assemble an unreviewed combination of safety rules.

| Setting | Default | Range | Notes |
| --- | ---: | --- | --- |
| `start-celsius` | 80 | 40–90 | Arms cooling above this temperature. |
| `recovery-celsius` | 70 | 30–85 | Restores normal power below this temperature. Must be at least 5°C below `start-celsius`. |
| `minimum-hold-seconds` | 120 | 60–600 | Shortest cooling cycle. |

These bounds are a **conservative working range, not a thermal certification.** Values outside them, or that violate the 5°C separation, are **rejected with an explanation — never silently clamped**, because a quietly adjusted threshold would misreport the policy actually running.

Two thresholds are deliberately *not* configurable and stay fixed:

- **90°C still cools immediately**, independently of `start-celsius`. Setting `start-celsius` to 90 therefore removes the earlier warning band but never disables cooling.
- Near-threshold polling is **derived** from `start-celsius` minus 5 (75°C by default), and continuous-recovery checks are derived from `recovery-celsius`. There are no separate knobs for them.

The rebound cap is `max(600, minimum-hold-seconds)`, so configuring a 600-second base hold is never capped below itself. A rebound chain built under earlier settings is restarted when the base hold changes, rather than doubling an obsolete value.

### The settings file

```text
~/Library/Application Support/Faux Fan/config.json
```

```json
{
  "minimum-hold-seconds" : 120,
  "recovery-celsius" : 70,
  "start-celsius" : 80,
  "version" : 1
}
```

Pretty-printed JSON, parsed by `JSONSerialization` — a standard parser, not a hand-rolled one. Absent keys keep their defaults; **unknown keys are rejected** rather than ignored, so a typo is reported instead of silently doing nothing. Booleans, quoted numbers, and `null` are rejected too.

- **No file** means the compiled defaults, with no notice.
- **An unreadable or invalid file** produces a notice in `config show`, `status`, and the UI. It never pauses automation, never reverts a running core to defaults, and never guesses at ownership: the last known valid settings stay in force until the file is fixed and reloaded.
- Writing over a file that is already unreadable is **refused** for `config set`, so a single edit cannot replace a broken file with defaults plus one edited field. `config reset` is the deliberate exception: it needs nothing from the existing file, so it replaces a malformed one in place.
- The file is read through a **bounded, regular-file-only** path: at most 64 KiB, `O_NOFOLLOW`, owner-checked, and non-blocking, so a settings path replaced by a symlink or a FIFO cannot redirect the core or stall the worker that polls temperatures.

Writes are **atomic** (`mkstemp` → `fsync` → `rename`) and serialized by a `config.lock` file beside the settings, taken exclusively by `config set`/`config reset` and shared by every reader, including core startup. That single lock is what makes an offline edit and a starting core safe together; readers additionally cannot observe a partial file, because only complete files are ever renamed into place. A caller that still cannot take the lock after one second **fails** rather than reading or writing unlocked; a reader that fails simply keeps the settings already in use, exactly as for any other unreadable file.

There is deliberately **no file watcher and no polling**: the file changes almost never, and a watcher would cost a wakeup source in a process whose whole point is to stay small. `config set` asks a running core to re-read immediately; a hand edit needs the explicit `config reload`.

### The Settings window

**Settings… (⌘,)** in the menu opens a standard titled, closable window with one row per setting — a text field, a stepper, and the field's range — plus the file's path, a result line, **Restore Defaults…**, **Reveal Settings File**, and **Save and Close**. It edits the same file through the same `CoreConfig` API the core and CLI use, so there is no second copy of the format, the bounds, the lock, or the atomic write.

- **Save and Close writes all three values as one atomic replacement.** Saving field by field could be rejected halfway and leave a combination nobody asked for — a lowered `start-celsius` momentarily less than 5°C from the stored `recovery-celsius` — so the window always hands over the whole tuple.
- **Moving between fields never saves.** Tab, a click into another row, or focus leaving the window ends editing without writing anything and keeps the text as typed; only Return in a field and **Save and Close** submit the draft.
- **Values are validated before anything is written**, with the same messages the CLI produces, and are **rejected rather than clamped**. A rejected draft is kept exactly as typed and the cursor returns to the field at fault; the file is not touched.
- **Saving and applying are reported separately.** Saving never starts the core and never enables automation: a core that is already running is asked to re-read, and its reply updates the menu's effective values without any extra polling. If nothing is running, the window says the file was saved and will be read at the next start. If a running core did not take it, the window says the file was saved but the core is still using its previous values.
- **The window closes only when the save is actually in force** — re-read by the running core, or stored with no core to read it. A rejected draft, and a save the running core did not apply, keep the window open with the reason on screen. **Restore Defaults…** always stays open on what it just repaired, and text typed while a write was in flight keeps the window open too: it was never saved, so dismissing the window would discard it silently.
- **A file that cannot be read is reported and preserved.** The window shows the notice, keeps showing the core's effective values, and refuses to overwrite the file with a draft. **Restore Defaults…**, confirmed first, is the explicit repair — the same deliberate exception as `config reset`.
- **Reveal Settings File** selects the file in Finder, or the folder it will be created in, and never creates either.

This file is **separate from the ownership journal and the permission model**. Automation and ownership stay in `dev.fauxfan.app` CFPreferences, which records what the app is currently doing to the system and must never be hand-edited; the sudoers fragment is unchanged. Nothing in the settings path reads or writes either.

### Applying settings to a running core

The core is the authority on effective settings; the CLI and the UI only display what it reports. Changes are applied **between engine operations**, never inside one:

- Changing a threshold **discards the continuous-temperature windows** measured against the old one, so samples taken under the previous threshold cannot complete a new arming or recovery decision.
- A **shorter minimum hold never shortens the cooling cycle in flight.** It is staged and reported as pending (in `config show`, `status --json`, and the menu) until the current cycle ends. A longer hold applies at once, which is always safe.
- An accepted reload **reschedules the next sample**, so a lowered `start-celsius` takes effect on the new cadence instead of waiting out a deadline the previous, slower one had already committed to. A reload that is rejected changes nothing, including the schedule.

## Optional UI / headless mode

- The menu-bar icon is the stock **snowflake** SF Symbol — the same one the **Enable automatic cooling** item carries. It is drawn plain while automation is enabled, and while it is paused the same snowflake carries a small **pause badge** in its lower-right corner: a disc with the stock `pause.fill` symbol punched out of it, over a transparent clearance ring so both marks stay legible once macOS flattens the template image to one colour. `snowflake.slash` is not used; its full-height stroke is cramped at status-item size. Both states are the same size, so the item's width never changes, and both turn **battery yellow (#FFDB4E)** while Low Power Mode is on, matching the supplied Tahoe screenshot. Both symbols ship with macOS 26, the deployment target. The icon follows the automation state as it is published, so a transition shows at once without any polling of its own.
- Uncheck **Show menu-bar icon**, then confirm **Hide icon**. The Swift/AppKit process exits completely; the core keeps the current automation setting and any owned cooling cycle. Hiding does not enable automation if it was paused.
- Open **Faux Fan** again from Finder or Spotlight to show the icon and reconnect to the same core. Opening the UI does not reset its thermal policy.
- The **Cooling policy** submenu and the minimum-hold line show the core's **effective** settings, never compiled defaults, so a configured core is described accurately. A staged minimum hold is labelled as pending.
- **Settings… (⌘,)** opens the standard Settings window, which edits the same JSON file as `faux-fan-core config set`. It is created when first opened and released when closed, so an app that never opens it carries none of its cost, and it never polls.
- **Stop cooling & quit** disables automation, restores only app-owned, still-matching Low Power Mode, and stops both processes. A failed restore refuses to stop and displays the error. If the core cannot be reached at all, quitting is confirmed explicitly: **Cancel** keeps the UI running so you can reconnect, and **Quit anyway** closes only the UI, warning that the core may still be running and that Low Power Mode, if it was cooling, must be turned off in System Settings → Battery.
- This does **not** install a login item or LaunchAgent. Open the app after login/reboot. The core is detached from the UI, not automatically restarted after a crash; reopening the app recovers its saved ownership. Headless errors pause automation and can be inspected by reopening the UI.
- Before updating/rebuilding a running version, use **Stop cooling & quit** (reopen the UI first if hidden), or run the older core's `faux-fan-core stop`, so the next launch starts the newly bundled core. Never run an older monolithic version alongside the new core. **v0.2.0 bumps the IPC protocol to 2**: a 0.1.x UI and a 0.2.0 core cannot talk, and either side reports exactly that, naming Stop cooling & quit as the fix.

The Swift core owns hardware detection, SMC reads, thermal policy, power writes, and the ownership journal. It uses Swift concurrency: an actor coordinates state, a cancellable polling task applies power-aware timing, and bounded concurrent socket handlers keep status responsive. Blocking OS calls run on dedicated Dispatch queues, never the cooperative executor. Two files import Foundation for JSON — `Core/CoreConfig.swift` for the settings file and `Core/CoreCLI.swift` for `--json` output. `Core/CoreConfig.swift` is the one core file the app target also compiles, so the Settings window reuses the shared file's rules instead of restating them. Nothing else in the core requires Foundation, AppKit, or Combine. The UI only requests snapshots and sends commands over a bounded, versioned local Unix socket in a mode-0700 user-private directory. Both ends check the peer UID; a file lock prevents competing cores. There are no TCP ports or additional privileged permissions. Visible-menu requests renew a short lease; closing/crashing the UI cannot leave fast menu polling running indefinitely.

The server runs at most four request handlers, with four buffered sockets and one waiting socket. Excess connections can be rejected under overload; responsiveness is not guaranteed when all handlers are stalled. Normal service resumes as stalled clients disconnect or time out. After an IPC failure, opening the menu retries connection (and starts the bundled core if needed), without adding hidden background retries or resetting a live core's automation state.

The production implementation is entirely Swift:

- `Core/CoolingEngine.swift`: state transitions and ownership journal; injected effects make failure cases testable without real writes.
- `Core/CoreRuntime.swift`: actor ownership, cancellable polling with timing tolerance, and serialized worker handoffs. A FIFO gate prevents reentrancy from overlapping power changes; canceling a caller never abandons an in-flight write or queued Pause. Status returns the last completed snapshot during a transition.
- `Core/CoreConfig.swift`: the settings file — pretty-printed JSON through `JSONSerialization`, strict validation, bounded regular-file reads, atomic writes, and the shared file lock. One of the two core files that import Foundation.
- `Core/CoreCLI.swift`: the command-line client, and the other Foundation importer. It sends existing socket commands and formats output; it holds no policy of its own, and reports saving a setting separately from a running core applying it.
- `Core/CoreServer.swift` and `Core/Main.swift`: bounded concurrent socket handlers, buffered termination signals, and a `posix_spawn` launcher. Swift never continues after `fork`; a fresh child detaches with `setsid` and acquires the lock before ownership recovery. Shutdown joins handlers before releasing hardware.
- `FauxFan/ThermalPolicy.swift`: pure value-type policy with optional timestamps and typed decisions, plus `ThermalSettings` — the three configurable values, their bounds, and their validation. Shared by the core, the CLI, and the UI, and free of Foundation.
- `FauxFan/SystemAccess.swift`: AppleSMC, hardware allowlist, strict profile parsing, and bounded subprocesses. Unsafe pointers stay at OS/ABI boundaries; SMC fields use explicit wire offsets rather than Swift struct layout.
- `FauxFan/CoreIPC.swift`: typed commands/snapshots with explicit encoding. **Protocol 2** (1,512 bytes) appends the effective settings, the staged hold, and any settings notice; every protocol-1 offset is preserved byte for byte. Clients read the 4-byte version header first, so a mismatched core produces the upgrade instruction instead of a receive timeout. Existing ownership preferences and sudoers permission are unchanged.

The bundled core builds in **Swift 6 language mode with complete strict-concurrency checking**, while the AppKit UI remains in Swift 5 mode. Engine values and effect closures are Sendable. The shared SMC connection and metadata have explicit locking; their low-level mutable storage uses narrowly scoped `nonisolated(unsafe)` declarations behind that lock. This OS boundary is manually synchronized rather than actor-isolated. Both targets deploy to macOS 26, the minimum this app supports.

### Core memory and verification

Swift concurrency is the production implementation, not an opt-in experiment; the synchronous server and duplicate experimental build have been removed. Run the safety suite and optional read-only memory measurement with:

```sh
bash scripts/check.sh
python3 scripts/measure-core.py --baseline v0.1.0  # Trusted previous release; supported, cool Air
```

The checks cover a blocked fake enable with a queued/canceled Pause, responsive status, no hidden paused polling, terminal Stop, failed restoration, daemon lifecycle, SIGTERM/SIGINT during slow initialization, and an incomplete client not blocking another connection. They also cover the settings file end to end: types, ranges, cross-field separation, unknown keys, schema version, defaults, atomic-write failure, the exclusive lock and its timeout, a symlink/FIFO/oversized file in place of the settings, reset repairing a malformed file, the configurable policy's active-cycle semantics, reload rescheduling, a core speaking the stale protocol, a socket nobody answers, and every CLI exit code, offline and against a live fixture. The Settings window is covered the same way: draft validation and cross-field rejection, the atomic whole-tuple save, a refused save preserving an unreadable file, the explicit repair, the busy rule, and lazy creation with release on close. Signal sources are registered before engine initialization, with a bounded stream retaining startup requests and coalescing bursts. CI runs these hardware-independent tests, including Thread Sanitizer; the memory measurement stays local. Fixture builds prohibit real power writes and preference persistence at compile time, and require both an explicit isolated socket and an explicit isolated settings directory: without `FF_CONFIG_DIRECTORY` a fixture has no settings location at all, answers reads with the compiled defaults, and refuses every write, so no test can reach the real file.

For memory measurements, use `vmmap -summary <core-pid>` outside Xcode and look at **Physical footprint**, not RSS or total mapped libraries. `scripts/measure-core.py --baseline <previous-release-tag>` builds both revisions identically and records three alternating paired trials of hidden and visible polling. CPU time, physical footprint, raw captures, source identity, and environment metadata are saved under `.build/core-benchmark/`. See [benchmark instructions](CONTRIBUTING.md#benchmarks); these local hardware measurements are not noisy CI performance gates.

The v0.2.0 core measured **2,320 / 2,304 / 2,304 KiB**, median **2.25 MiB**, on the local M4 Air / macOS 26.6.2 / Swift 6.3.3. Measured immediately before the change on the same machine and in the same session, the v0.1.1 core was **2,112 / 2,144 / 2,144 KiB**, median **2.09 MiB**. The delta is **160 KiB (+7.5%)** for the **whole v0.2 feature set** — the settings file, the CLI, the larger snapshot, and every supporting change — not for any single one of them; nothing here attributes it to a particular import. Re-measured after the final round of fixes, the same fixture recorded **2,304 / 2,304 / 2,304 KiB**, median **2.25 MiB** — unchanged. The real UI adapter also passed connect/sample/hide/reconnect/stop checks against its read-only fixture, including reading a non-default settings file end to end.

#### Why JSON, and what it cost

The settings file needed to be human-readable *and* parsed by a standard parser, not a hand-rolled one. CoreFoundation offers no public JSON API, so JSON means importing Foundation into the core. Three matched fixtures, built `-Osize -whole-module-optimization` for arm64/macOS 13 and measured concurrently with `vmmap -summary`, isolate that cost:

| Fixture | Physical footprint |
| --- | ---: |
| `Darwin` + `CoreFoundation` only | 1,488 KiB |
| plus `Foundation` and a `JSONSerialization` round trip | 2,160 KiB |
| plus a `CFPropertyList` XML round trip, no Foundation | 1,536 KiB |

In these isolated fixtures Foundation costs about **672 KiB** and XML plist about **48 KiB**. They measure three small programs, not the core: the core already links `libswiftCoreFoundation`, `libswiftObjectiveC`, `libswiftDispatch`, IOKit and the Objective-C runtime, so much of Foundation's dependency graph is resident there either way. The fixtures show that the isolated cost is real but not additive with the core's existing dependencies; they do **not** predict what removing Foundation from the full core would save, which has not been measured. These three fixtures were one-off programs and are not checked in, so the table is a recorded observation rather than something `scripts/` reproduces; the core's own footprint is reproducible with `scripts/measure-core.py`.

JSON was chosen anyway. An XML-plist core would have to remove Foundation *entirely* to save anything at all, which also means dropping `--json` output and rewriting the file I/O on raw POSIX — and no such core was built, so the saving is unmeasured rather than known. Against that speculative saving, a `<key>start-celsius</key><integer>80</integer>` file with a DTD header is markedly worse to read and hand-edit than four lines of JSON, and hand-editing is the whole point of this file. A 160 KiB v0.1.1 → v0.2.0 delta on a background process that is already 2.1 MiB, in exchange for a genuinely editable file, a standard parser, and machine-readable CLI output, is the trade this project takes. The numbers above are recorded so the decision can be revisited with evidence rather than re-argued.

The earlier matched prototype comparison on the M4 Air measured **1.78 MiB synchronous → 2.09 MiB async**, a median increase of **320 KiB (~18%)**. That is historical prototype evidence, not a measurement of every production state. Read-only measurements exclude power writes, persistent ownership recovery, sustained client load, and long-running behavior; they do not establish faster sampling or a universal RAM ceiling. Keeping the UI visible incurs its separate AppKit/Swift footprint.

### C versus bare Swift experiment

Run `python3 scripts/compare-memory.py` on a supported Air with a full Git clone (about three minutes). This preserves the **original pre-rewrite experiment**, extracting its historical C readers from Git into `.build`, not into the production build. It builds matched C and ordinary Swift sampling fixtures outside Xcode, not replacement production cores. Swift uses a struct, arrays, an optional maximum, and a lazy collection operation, importing Darwin rather than Foundation/AppKit. Both link the same historical C hardware/profile reader objects and CoreFoundation/IOKit. C uses `-Os`; Swift uses `-Osize -whole-module-optimization`; both target arm64/macOS 13.

Measured on 2026-09-07, M4 Air (`Mac16,12`), macOS 26.6.2, Swift 6.3.3 / Apple clang 21:

| Physical footprint (KiB, `vmmap`) | C | Swift |
| --- | ---: | ---: |
| Before hardware I/O, all three runs | 1,440 | 1,424 |
| After polling, run 1 | 1,808 | 1,760 |
| After polling, run 2 (reversed launch order) | 1,824 | 1,792 |
| After polling, run 3 | 1,792 | 1,760 |

Each pair runs concurrently for roughly 55 seconds: five CPU-temperature samples ten seconds apart, with two profile reads forty seconds apart. All samples/profile reads succeeded. Captures are at approximately 2 and 49 seconds. Median total process CPU time was about 17 ms for each language; this includes startup and measurement effects, excludes final report formatting, and is not a throughput benchmark. Executables were 37,760 bytes (C) and 58,072 bytes (Swift), excluding shared libraries.

**Result: essentially the same footprint for this workload**, not a multi-megabyte Swift penalty. Differences of a few memory pages are not evidence that Swift is inherently smaller. Shared-library mappings are not counted as if each process privately owns them. This historical experiment omits the policy, socket server, ownership persistence, power transitions, and long-running/error behavior; see the separate Swift core measurement above. Raw `vmmap`, workload, and toolchain/linkage reports are saved under `.build/memory-comparison/` and are overwritten on rerun. This hardware-dependent experiment is intentionally not part of CI.

## Adaptive cooling

Values marked **(configurable)** come from the settings file; the rest are fixed. Defaults are shown.

| Condition | Action |
| --- | --- |
| Hottest available CPU sensor above 80°C **(configurable)** for 6 seconds | Enable Low Power Mode |
| At least 90°C | Enable immediately on the next sample, whatever the configured start is |
| Cooling | Hold Low Power Mode for at least 2 minutes **(configurable)** |
| Below 70°C **(configurable)** for 45 continuous seconds, not rising faster than 0.1°C/sec, minimum hold complete | Restore normal power mode |
| Reheat within 10 minutes of restoring performance | Double the next minimum hold: 4, 8, then at most 10 minutes or the configured base hold, whichever is longer |
| More than 10 minutes without another cooling cycle | Reset the next hold to the configured minimum |
| Menu open: cool / near threshold or cooling | Sample every 5 / 2 seconds |
| Menu closed: automation on, normal power, cool / approaching 75°C (start minus 5) | Sample every 10 / 2 seconds |
| Menu closed: Low Power Mode active | Check every 40 seconds during the hold or while still warm |
| Menu closed: owned cooling, below 70°C, within 45 seconds of the minimum hold ending | Switch to 2-second checks to verify continuous cooling |
| Menu closed: automation paused and no owned cooling cycle | No polling until the menu opens |
| Missing readings or long sampling gap | Reset continuous-temperature windows; never infer that the CPU cooled |
| A threshold changes while running | Reset continuous-temperature windows; never count samples measured against the old threshold |
| A shorter minimum hold is configured during a cooling cycle | Stage it for the next cycle; never cut the cycle in flight short |

Opening the menu requests fresh details immediately. Temperature reads use SMC directly, not the heavier privileged `powermetrics` process. Sensor metadata is cached per connection; temperatures are always read live, and reconnecting clears the cache. Hidden automation reads the CPU sensors needed to determine the hottest temperature; averages and sensor labels require no additional system queries.

Power profiles are normally read in-process through the same `IOPMCopyPMPreferences` SPI used by Apple's `pmset -g custom`. This private interface is resolved dynamically; if unavailable or its dictionary format is unrecognized, the core falls back to `pmset`. Both battery and charger values must be valid. Profiles are refreshed at the next poll after 40 seconds while hidden (5 seconds while open), on menu opening, and before automatic power changes. Safety-critical transition checks, restoration, and write verification retain fresh `pmset` reads to avoid relying on in-process preference-cache invalidation. Writes still use the narrowly authorized `pmset` commands.

Hidden 10- and 40-second timers allow 1 and 4 seconds of scheduling tolerance so macOS can coalesce wakeups. Live menu, near-threshold, and continuous-recovery checks retain the small 0.3-second tolerance; opening the menu requests a refresh with no added tolerance. Sparse 40-second readings never count as the required continuous cooling window; recovery requires fresh, closely spaced readings. This can intentionally delay restoration slightly beyond the minimum hold.

Normal power mode means Low Power Mode off, not an override of Apple's own thermal throttling. This is a comfort/performance preference, not a replacement for macOS thermal protection or a guaranteed temperature ceiling.

## Hardware and sensors

The allowlist covers M1–M5 MacBook Air identifiers, including both screen sizes where available. Intel Airs, MacBook Pros, desktops, and unknown future models cannot enable automation. A positive SMC fan count also prevents sensor use. Model identifiers come from [Apple's identification guide](https://support.apple.com/en-us/102869).

Temperatures use a small read-only IOKit AppleSMC client. The wire structure is documented by Apple's historical PowerManagement source; sensor identifiers are based on the community [Stats sensor catalogue](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift). No third-party source is bundled. Apple provides no stable public CPU-temperature API: keys and availability can change with hardware/macOS. Only valid available CPU readings are used; absent and parked sensors are omitted, not treated as zero. **M4 Air is locally hardware-tested; other generations need on-device validation.** An unsupported sensor interface leaves the app monitoring-only rather than guessing temperatures.

## Permission and settings safety

The lightweight local-build approach uses a root-owned, mode-0440 sudoers fragment at `/etc/sudoers.d/faux-fan-<numeric UID>`. Setup validates it with `visudo` before installation. It permits only these exact commands for your account:

```sh
/usr/bin/pmset -a lowpowermode 0
/usr/bin/pmset -a lowpowermode 1
```

There are no wildcard arguments, root shells, or app-writable privileged executables. **This permission belongs to your account, not exclusively to this app:** other programs running as you can invoke these two commands. It applies to battery and charger profiles. The app is intentionally not sandboxed or Mac App Store compatible. A distributable product would benefit from a signed, authenticated ServiceManagement helper instead of this local-use permission mechanism.

- Changing a setting never enables automation, never starts the core, and never writes the ownership journal or the sudoers permission.
- Automation only begins a cycle when Low Power Mode is off in **both** profiles. Pre-existing user-enabled Low Power Mode is never turned off.
- Pause, Quit, and Remove permission restore settings only if Faux Fan owns the cooling cycle and both profiles still match its expected state.
- Detected external changes during a cycle relinquish ownership and pause automation. Concurrent identical writes by another app cannot be distinguished; avoid running competing power-mode utilities.
- Failed authorization or commands pause automation and show the error rather than repeatedly prompting.
- Ownership is recorded before a transition to support recovery after an interrupted run. The core shares the existing `dev.fauxfan.app` automation/ownership preferences, so an existing installation needs no reauthorization. Following an unclean core exit during cooling, Low Power Mode may remain on until the next launch/recovery or manual adjustment in System Settings. Hiding the UI is not a core exit.
- If restoration fails, Quit is canceled so the failure is visible. Restore manually in System Settings → Battery, then quit again.
- **Remove permission…** restores any owned cycle, disables automation, and removes the sudoers fragment after administrator approval. Deleting the app alone does not remove the permission. Manual removal: `sudo rm /etc/sudoers.d/faux-fan-$(id -u)`.

## Verify without changing power settings

```sh
bash scripts/check.sh             # Swift policy, settings, SMC, core safety/IPC/lifecycle/CLI, parser, and native menu checks
bash scripts/check.sh --sensors   # Also read this Mac's real CPU sensors and profiles
# Quit any running copy first, then inspect a native menu fixture:
open '.build/Build/Products/Release/Faux Fan.app' --args --preview-state cooling
```

Preview states are `monitoring`, `cooling`, and `unavailable`. Click the status icon to inspect the real native menu; use macOS screenshots or Accessibility tools to verify it. Preview mode does not read/write preferences, request privileges, or change power settings, including when quitting a simulated cooling cycle. The thermal checks use a simulated clock, so no stress test is needed. Privileged installation and actual `pmset` writes require an explicit manual acceptance test; they are not exercised by this suite.

`scripts/check.sh` builds `.build/checks/read-only-core` with `CORE_READ_ONLY`: real read-only hardware/profile access, with persistence and all power writes disabled at compile time. It requires an isolated socket path (optionally followed by `--daemon`). `Tests/CoreProbe.swift` sends commands to an explicitly supplied fixture socket. The UI's `--preview-core-socket <path>` option connects only to that fixture and never falls back to launching the production core. `Tests/CoreClientChecks.swift` exercises the real UI adapter against that fixture. These are intended for headless memory and UI integration checks; regular builds have no core test mode. Fixture builds also honour `FF_CONFIG_DIRECTORY`, so no check or measurement ever reads or creates anything under Application Support; production builds ignore that variable entirely. The hardware-independent `CORE_TESTING` executable uses synthetic readings and is the only server launched by default CI checks.
