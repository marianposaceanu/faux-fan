# Contributing

Requires Apple Silicon, macOS 26+, Xcode 26+, and Python 3 for repository checks. The app has no third-party runtime dependencies. Choose your own development signing team locally; do not commit personal Xcode state or credentials.

## Conventional Commits

Enable the checked-in commit-message hook once per clone:

```sh
git config core.hooksPath .githooks
```

Use `type(scope): description` (scope optional), at most 100 characters:

```text
feat(menu): add a sensor submenu
fix(core): preserve manually enabled low power mode
perf(core): coalesce hidden polling timers
ci: validate release packages
```

Allowed types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`, `revert`. Use `!` and a `BREAKING CHANGE:` footer for incompatible changes. Use a conventional PR title too; CI checks it and all non-merge commit headers in the change. Squash merging is recommended. Hooks are local and bypassable; CI is the shared check, not a branch-protection rule.

## Checks

```sh
python3 -m unittest discover -s Tests -p '*Tests.py'
python3 scripts/check-commits.py --range HEAD
bash scripts/check.sh
```

`scripts/check.sh` also builds and runs `Tests/ConfigChecks.swift` (settings format, validation, bounded reads, atomic writes, locking and lock timeout, fail-closed isolation, configurable policy), `Tests/SettingsChecks.swift` (the Settings window: reading the persisted file, draft validation, the atomic whole-tuple save, saving reported separately from applying, the explicit repair of a malformed file, and lazy creation/release on close) and the CLI half of `Tests/CoreIntegrationTests.py` (offline and live commands, exit codes, stale protocol, an unanswered socket). Every fixture points at its own settings directory through `FF_CONFIG_DIRECTORY`; a fixture build started without one has no settings location and refuses to write, so tests never touch `~/Library/Application Support/Faux Fan`.

CI runs repository checks on Linux and hardware-independent Swift tests plus unsigned Debug/Release builds on an Apple Silicon macOS runner. Python exercises the isolated core's socket/lifecycle contract. Failures retain diagnostic logs for seven days. Actions are pinned to commit hashes; Dependabot proposes weekly updates. Private-repository Actions usage counts against the owner's plan.

For hardware checks use `bash scripts/check.sh --sensors` (read-only). For UI changes, inspect the native menu using the documented preview fixtures. `Tests/SettingsChecks.swift` also renders the Settings window with `--screenshot <directory>`, which writes `settings-default.png`, the three states of a save (`settings-before-save.png`, `settings-saving.png`, `settings-saved.png`), `settings-busy.png`, `settings-focus-moved.png` (typed into a row and tabbed out: still open, still unsaved) and `settings-invalid.png` by caching the window's own display — window-only, so no screen recording and no other window is captured. It needs the same fixture arguments as the checks:

```sh
directory="$(mktemp -d)"
.build/checks/settings-checks --preview-core-socket "$directory/absent.sock" --screenshot "$directory"
```

`Tests/MenuChecks.swift --screenshot <directory>` does the same for the status menu: it pops the menu up natively and caches that menu window alone into `menu.png`, so item images and title alignment can be inspected as macOS actually draws them. It also writes `menu-bar-icons.png`, a window of real `NSImageView`s holding the very images the status item is given, so the paused, enabled and Low Power states of the menu-bar icon can be compared at the item's own 18pt size, each shown over a light and a dark backdrop in the matching appearance.

```sh
.build/checks/menu-checks --screenshot "$directory"
``` Never exercise real power writes or administrator setup as an automated test. Changes to the thermal policy, authorization, and ownership/restoration need explicit safety review.

Settings and CLI work has two extra rules. Checks must never read or write the real settings file: fixture builds honour `FF_CONFIG_DIRECTORY`, and every check points it at a temporary directory. And the CLI must stay a client — it sends existing socket commands and formats output. Any new thermal decision, sensor read, or `pmset` call belongs in the core, not in `Core/CoreCLI.swift`.

The Settings window is a client too. `Core/CoreConfig.swift` — the one core file the app target compiles, through an explicit file reference in `FauxFan.xcodeproj` — stays the only place that knows the file's location, format, bounds, lock, and atomic write; `FauxFan/SettingsStore.swift` only assembles a draft and hands the whole tuple back. Do not restate a bound or a message in the UI, do not write the file from AppKit code, and keep saving separate from applying: saving must never start the core, enable automation, or claim that a running core picked up a change it did not.

Adding a configurable setting is a deliberate decision, not a default. The three in `ThermalSettings` are configurable because they are the ones a user can reason about; the debounce, recovery window, polling cadences, rebound doubling, and ownership protections stay automatic so a settings file cannot assemble an unreviewed combination of safety rules. New settings need the same treatment as a policy change: explicit bounds, cross-field validation, rejection rather than clamping, and checks for how they apply to a cooling cycle already in flight.

## Benchmarks

For deliberate CPU-contention tests, use `python3 scripts/cpu-load.py --workers 4 --seconds 30` in a separate terminal. Never launch unbounded `yes` loops. The helper tracks only its own children, terminates and reaps them on exit/interruption, and confirms cleanup. Each worker also expires independently (maximum five minutes) if the supervisor is forcibly killed. Verify the cleanup message before reporting completion; never use broad `pkill yes` cleanup. Keep CPU load out of performance measurements and do not change power settings to run a load test.

Performance claims between releases come from `scripts/measure-core.py`, which compares a trusted local Git revision with your current worktree on one machine:

```sh
python3 scripts/measure-core.py --baseline HEAD
```

It archives the baseline revision's core sources out of Git, builds both sides with identical settings (`-swift-version 6 -strict-concurrency=complete -Osize -whole-module-optimization -target arm64-apple-macosx26.0 -D CORE_READ_ONLY`, matching `scripts/build-core.sh`), then runs three paired trials that alternate which revision goes first so drift in machine state falls on both sides equally. Each run enables automation, takes a 60-second hidden-mode window and a 30-second visible-mode window, each opened after a 20-second warmup. `--trials`, `--warmup`, `--hidden`, `--visible`, `--output` and `--keep-build` override the defaults; a default run takes about twenty minutes. Run it on a cool, idle, mains-stable Mac.

The baseline revision is compiled and executed, so pass only a ref you already trust in your own clone — never one fetched from an untrusted remote. The two revisions speak different IPC protocols (1 before the settings work, 2 after), so each side is driven by the test client that shipped with it. Only the `CORE_READ_ONLY` fixture runs: no power writes, no real settings file, no contact with an installed app or the live core. Every run gets its own socket and `FF_CONFIG_DIRECTORY`, and the temporary archived sources and binaries are deleted afterwards.

Results land in `.build/core-benchmark`: raw `vmmap` captures under `raw/`, `results.json` with every sample, `summary.md`, and `metadata.json` recording the toolchain, OS, hardware, baseline commit, and the current worktree's dirty state and per-file source digests, alongside `current-diff.patch`. Two caveats belong in any report of these numbers. CPU is a delta of the cumulative `ps -o time` figure, which the kernel accumulates in coarse scheduler ticks — a near-idle core sits close to the accounting floor, so compare orders of magnitude, not percentages. Memory is `vmmap` physical footprint, not resident set size.

A run also validates what it measures: it requires valid CPU readings below 75°C at the window boundaries, and aborts if sampled snapshots report power ownership or changed Low Power profiles. This does not detect every transient between samples or measure hot/Low Power operation. There is no CPU or memory threshold anywhere, in the tooling or in CI; these numbers are far too noisy for a pass/fail gate, so treat the benchmark as a manual measurement you rerun yourself. `Tests/BenchmarkTests.py` covers the parsing, delta and report logic and the invalid inputs without touching hardware, and runs as part of the `unittest discover` command above.

The shared scheme is `FauxFan`; tests run through `scripts/check.sh`, not an XCTest target. See [README](README.md) for build commands, architecture, and preview modes, and [RELEASING](RELEASING.md) for distribution.
