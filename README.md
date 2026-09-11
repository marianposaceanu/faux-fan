# Faux Fan

A tiny, dependency-free macOS cooling utility for fanless Apple Silicon MacBook Airs. An optional half-fan icon opens live CPU temperatures, power profiles, automation status, and a per-sensor submenu. A separate unprivileged Swift core keeps working when the UI exits. No Dock icon, accounts, Internet access, analytics, or root daemon.

The UI uses standard AppKit `NSStatusItem`, `NSMenu`, and `NSMenuItem` components, inheriting Tahoe's native appearance and screen-aware menu positioning. There are no SwiftUI hosting views, custom popovers, charts, or custom window coordinates. Open menus show completed samples without flashing an intermediate busy state, and unchanged menu items are not invalidated. Hidden menus incur no UI-refresh work.

## Architecture

```diagram
                        ┌────────────────────────────┐
                        │ Optional Swift/AppKit UI   │
                        │ Menu bar, no Dock icon     │
                        │ Hide icon → UI exits       │
                        └─────────────┬──────────────┘
                                      ▲
                                      │   Same-user Unix socket
                                      ▼   (versioned, peer UID checked)
                        ┌─────────────┴──────────────┐
                        │ Detached Swift core        │
                        │ Thermal policy + ownership │
                        │ Keeps working headless     │
                        └─────────────┬──────────────┘
              ┌───────────────────────┼───────────────────────┐
              │ read                  │ read                  │ write (sudo)
              ▼                       ▼                       ▼
    ┌───────────────────┐   ┌───────────────────┐   ┌───────────────────┐
    │ AppleSMC          │   │ Power profiles    │   │ Narrow sudo rule  │
    │ Read CPU temps    │   │ Read preferences  │   │ pmset LPM 0 / 1   │
    └───────────────────┘   └───────────────────┘   └───────────────────┘
```

Box-and-arrow style inspired by [ASCII Diagrams](https://asciidiagrams.github.io/). Only the two authorized `pmset` writes run with elevated privileges; neither the UI nor core runs as root.

[Contributing & Conventional Commits](CONTRIBUTING.md) · [Release process](RELEASING.md) · [CI](https://github.com/marianposaceanu/faux-fan/actions/workflows/ci.yml)

## Run

1. Open `FauxFan.xcodeproj` in Xcode 16 or newer.
2. Select **FauxFan → My Mac** and Run (⌘R). Requires macOS 13+ and Apple Silicon. Xcode builds the UI and bundled Swift core using the project's configured signing identity.
3. Click the half-fan in the menu bar. Monitoring starts immediately.
4. Choose **Enable automatic cooling**, review the permission explanation, and authorize once with an administrator account. Subsequent launches remember the automation setting.

For another developer account, select your own signing team in Xcode. CI builds without signing credentials. Downloadable releases, when available, are in the private repository's [Releases](https://github.com/marianposaceanu/faux-fan/releases); check their signing/notarization status before installing.

Command-line build (does not change your selected Xcode):

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project FauxFan.xcodeproj -scheme FauxFan \
  -configuration Release -derivedDataPath .build build
open '.build/Build/Products/Release/Faux Fan.app'
```

## Optional UI / headless mode

- Uncheck **Show menu-bar icon**, then confirm **Hide icon**. The Swift/AppKit process exits completely; the core keeps the current automation setting and any owned cooling cycle. Hiding does not enable automation if it was paused.
- Open **Faux Fan** again from Finder or Spotlight to show the icon and reconnect to the same core. Opening the UI does not reset its thermal policy.
- **Stop cooling & quit** disables automation, restores only app-owned, still-matching Low Power Mode, and stops both processes. A failed restore refuses to stop and displays the error. If the core cannot be reached at all, quitting is confirmed explicitly: **Cancel** keeps the UI running so you can reconnect, and **Quit anyway** closes only the UI, warning that the core may still be running and that Low Power Mode, if it was cooling, must be turned off in System Settings → Battery.
- This does **not** install a login item or LaunchAgent. Open the app after login/reboot. The core is detached from the UI, not automatically restarted after a crash; reopening the app recovers its saved ownership. Headless errors pause automation and can be inspected by reopening the UI.
- Before updating/rebuilding a running version, use **Stop cooling & quit** (reopen the UI first if hidden), so the next launch starts the newly bundled core. Never run an older monolithic version alongside the new core.

The Swift core owns hardware detection, SMC reads, thermal policy, power writes, and the ownership journal. It uses Swift concurrency: an actor coordinates state, a cancellable polling task applies power-aware timing, and bounded concurrent socket handlers keep status responsive. Blocking OS calls run on dedicated Dispatch queues, never the cooperative executor. The core requires no Foundation, AppKit, or Combine. The UI only requests snapshots and sends commands over a bounded, versioned local Unix socket in a mode-0700 user-private directory. Both ends check the peer UID; a file lock prevents competing cores. There are no TCP ports or additional privileged permissions. Visible-menu requests renew a short lease; closing/crashing the UI cannot leave fast menu polling running indefinitely.

The server runs at most four request handlers, with four buffered sockets and one waiting socket. Excess connections can be rejected under overload; responsiveness is not guaranteed when all handlers are stalled. Normal service resumes as stalled clients disconnect or time out. After an IPC failure, opening the menu retries connection (and starts the bundled core if needed), without adding hidden background retries or resetting a live core's automation state.

The production implementation is entirely Swift:

- `Core/CoolingEngine.swift`: state transitions and ownership journal; injected effects make failure cases testable without real writes.
- `Core/CoreRuntime.swift`: actor ownership, cancellable polling with timing tolerance, and serialized worker handoffs. A FIFO gate prevents reentrancy from overlapping power changes; canceling a caller never abandons an in-flight write or queued Pause. Status returns the last completed snapshot during a transition.
- `Core/CoreServer.swift` and `Core/Main.swift`: bounded concurrent socket handlers, buffered termination signals, and a `posix_spawn` launcher. Swift never continues after `fork`; a fresh child detaches with `setsid` and acquires the lock before ownership recovery. Shutdown joins handlers before releasing hardware.
- `FauxFan/ThermalPolicy.swift`: pure value-type policy with optional timestamps and typed decisions.
- `FauxFan/SystemAccess.swift`: AppleSMC, hardware allowlist, strict profile parsing, and bounded subprocesses. Unsafe pointers stay at OS/ABI boundaries; SMC fields use explicit wire offsets rather than Swift struct layout.
- `FauxFan/CoreIPC.swift`: typed commands/snapshots with explicit encoding compatible with the original 960-byte protocol-1 C record. Existing ownership preferences and sudoers permission are unchanged.

The bundled core builds in **Swift 6 language mode with complete strict-concurrency checking**, while the AppKit UI remains in Swift 5 mode. Engine values and effect closures are Sendable. The shared SMC connection and metadata have explicit locking; their low-level mutable storage uses narrowly scoped `nonisolated(unsafe)` declarations behind that lock. This OS boundary is manually synchronized rather than actor-isolated. Both targets retain macOS 13 compatibility.

### Core memory and verification

Swift concurrency is the production implementation, not an opt-in experiment; the synchronous server and duplicate experimental build have been removed. Run the safety suite and optional read-only memory measurement with:

```sh
bash scripts/check.sh
python3 scripts/measure-core.py  # Supported, cool Air; about 140 seconds
```

The checks cover a blocked fake enable with a queued/canceled Pause, responsive status, no hidden paused polling, terminal Stop, failed restoration, daemon lifecycle, SIGTERM/SIGINT during slow initialization, and an incomplete client not blocking another connection. Signal sources are registered before engine initialization, with a bounded stream retaining startup requests and coalescing bursts. CI runs these hardware-independent tests, including Thread Sanitizer; the memory measurement stays local. Fixture builds prohibit real power writes and preference persistence at compile time and require explicit isolated sockets.

For memory measurements, use `vmmap -summary <core-pid>` outside Xcode and look at **Physical footprint**, not RSS or total mapped libraries. `scripts/measure-core.py` records three optimized read-only runs after 45 seconds of hidden polling, saving raw captures under `.build/core-footprint/`.

The migrated Swift 6 core measured **2,160 / 2,144 / 2,144 KiB**, median **2.09 MiB**, on the local M4 Air / macOS 26.6.2 / Swift 6.3.3. The real UI adapter also passed connect/sample/hide/reconnect/stop checks against its read-only fixture.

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

| Condition | Action |
| --- | --- |
| Hottest available CPU sensor above 80°C for 6 seconds | Enable Low Power Mode |
| At least 90°C | Enable immediately on the next sample |
| Cooling | Hold Low Power Mode for at least 2 minutes |
| Below 70°C for 45 continuous seconds, not rising faster than 0.1°C/sec, minimum hold complete | Restore normal power mode |
| Reheat within 10 minutes of restoring performance | Double the next minimum hold: 4, 8, then at most 10 minutes |
| More than 10 minutes without another cooling cycle | Reset the next hold to 2 minutes |
| Menu open: cool / near threshold or cooling | Sample every 5 / 2 seconds |
| Menu closed: automation on, normal power, cool / approaching 80°C | Sample every 10 / 2 seconds |
| Menu closed: Low Power Mode active | Check every 40 seconds during the hold or while still warm |
| Menu closed: owned cooling, below 70°C, within 45 seconds of the minimum hold ending | Switch to 2-second checks to verify continuous cooling |
| Menu closed: automation paused and no owned cooling cycle | No polling until the menu opens |
| Missing readings or long sampling gap | Reset continuous-temperature windows; never infer that the CPU cooled |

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

- Automation only begins a cycle when Low Power Mode is off in **both** profiles. Pre-existing user-enabled Low Power Mode is never turned off.
- Pause, Quit, and Remove permission restore settings only if Faux Fan owns the cooling cycle and both profiles still match its expected state.
- Detected external changes during a cycle relinquish ownership and pause automation. Concurrent identical writes by another app cannot be distinguished; avoid running competing power-mode utilities.
- Failed authorization or commands pause automation and show the error rather than repeatedly prompting.
- Ownership is recorded before a transition to support recovery after an interrupted run. The core shares the existing `dev.fauxfan.app` automation/ownership preferences, so an existing installation needs no reauthorization. Following an unclean core exit during cooling, Low Power Mode may remain on until the next launch/recovery or manual adjustment in System Settings. Hiding the UI is not a core exit.
- If restoration fails, Quit is canceled so the failure is visible. Restore manually in System Settings → Battery, then quit again.
- **Remove permission…** restores any owned cycle, disables automation, and removes the sudoers fragment after administrator approval. Deleting the app alone does not remove the permission. Manual removal: `sudo rm /etc/sudoers.d/faux-fan-$(id -u)`.

## Verify without changing power settings

```sh
bash scripts/check.sh             # Swift policy, SMC, core safety/IPC/lifecycle, parser, and native menu checks
bash scripts/check.sh --sensors   # Also read this Mac's real CPU sensors and profiles
# Quit any running copy first, then inspect a native menu fixture:
open '.build/Build/Products/Release/Faux Fan.app' --args --preview-state cooling
```

Preview states are `monitoring`, `cooling`, and `unavailable`. Click the status icon to inspect the real native menu; use macOS screenshots or Accessibility tools to verify it. Preview mode does not read/write preferences, request privileges, or change power settings, including when quitting a simulated cooling cycle. The thermal checks use a simulated clock, so no stress test is needed. Privileged installation and actual `pmset` writes require an explicit manual acceptance test; they are not exercised by this suite.

`scripts/check.sh` builds `.build/checks/read-only-core` with `CORE_READ_ONLY`: real read-only hardware/profile access, with persistence and all power writes disabled at compile time. It requires an isolated socket path (optionally followed by `--daemon`). `Tests/CoreProbe.swift` sends commands to an explicitly supplied fixture socket. The UI's `--preview-core-socket <path>` option connects only to that fixture and never falls back to launching the production core. `Tests/CoreClientChecks.swift` exercises the real UI adapter against that fixture. These are intended for headless memory and UI integration checks; regular builds have no core test mode. The hardware-independent `CORE_TESTING` executable uses synthetic readings and is the only server launched by default CI checks.
