#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export TSAN_OPTIONS="${TSAN_OPTIONS:-halt_on_error=1}"
mkdir -p .build/checks
# Every fixture supplies its own isolated settings directory. Clearing it here
# keeps a stray value in the developer's environment from redirecting one of them
# at a real settings file.
unset FF_CONFIG_DIRECTORY
shared=(FauxFan/SystemAccess.swift FauxFan/CoreIPC.swift FauxFan/ThermalPolicy.swift)
runtime=(Core/CoreConfig.swift Core/CoolingEngine.swift Core/CoreRuntime.swift Core/CoreServer.swift)
core=("${runtime[@]}" Core/CoreCLI.swift Core/Main.swift)
ui=(FauxFan/PowerControl.swift FauxFan/Hardware.swift)
# The settings file is shared: the core reads it, the CLI edits it, and the UI's
# Settings window edits it through the same API. Xcode compiles Core/CoreConfig.swift
# into the app target for the same reason.
settings=(Core/CoreConfig.swift FauxFan/SettingsStore.swift)
# The core and its shared helpers are compiler-checked in Swift 6 language mode,
# at the bundled core's deployment target so this catches the same code Xcode
# builds. The AppKit UI target still builds in Swift 5 mode; its checks match it.
strict=(-swift-version 6 -strict-concurrency=complete -target arm64-apple-macosx13.0)
legacy=(-swift-version 5)

# Every test binary excludes real power writes at compile time.
xcrun swiftc "${strict[@]}" -D CORE_TESTING FauxFan/SystemAccess.swift Tests/SystemAccessChecks.swift \
  -o .build/checks/system-checks
.build/checks/system-checks
xcrun swiftc "${strict[@]}" -D CORE_TESTING "${shared[@]}" Core/CoreConfig.swift Core/CoolingEngine.swift \
  Tests/EngineChecks.swift -o .build/checks/engine-checks
.build/checks/engine-checks
# Settings file format, validation, atomic writes, locking, and the configurable
# policy. The fixture override keeps every write inside a temporary directory.
xcrun swiftc "${strict[@]}" -D CORE_TESTING "${shared[@]}" Core/CoreConfig.swift Tests/ConfigChecks.swift \
  -o .build/checks/config-checks
.build/checks/config-checks
# Actor isolation, worker handoff, cancellation, and shutdown of the live runtime.
xcrun swiftc "${strict[@]}" -D CORE_TESTING "${shared[@]}" "${runtime[@]}" Tests/RuntimeChecks.swift \
  -o .build/checks/runtime-checks
.build/checks/runtime-checks
xcrun swiftc "${strict[@]}" -Osize -D CORE_TESTING "${shared[@]}" "${core[@]}" -o .build/checks/swift-core
python3 Tests/CoreIntegrationTests.py .build/checks/swift-core

# Thread Sanitizer covers the same runtime and lifecycle contract. Unoptimized
# so the reports stay readable; the sanitizer needs no privileges or hardware.
xcrun swiftc "${strict[@]}" -sanitize=thread -D CORE_TESTING FauxFan/SystemAccess.swift \
  Tests/SystemAccessChecks.swift -o .build/checks/system-checks-tsan
.build/checks/system-checks-tsan
xcrun swiftc "${strict[@]}" -sanitize=thread -D CORE_TESTING "${shared[@]}" "${runtime[@]}" \
  Tests/RuntimeChecks.swift -o .build/checks/runtime-checks-tsan
.build/checks/runtime-checks-tsan
xcrun swiftc "${strict[@]}" -sanitize=thread -D CORE_TESTING "${shared[@]}" "${core[@]}" \
  -o .build/checks/swift-core-tsan
python3 Tests/CoreIntegrationTests.py .build/checks/swift-core-tsan

# Safe real-hardware fixture: explicit isolated socket, no preferences or power writes.
xcrun swiftc "${strict[@]}" -Osize -whole-module-optimization -D CORE_READ_ONLY "${shared[@]}" "${core[@]}" \
  -o .build/checks/read-only-core
xcrun swiftc "${legacy[@]}" -D CORE_READ_ONLY "${shared[@]}" Tests/CoreProbe.swift -o .build/checks/core-probe
xcrun swiftc "${legacy[@]}" -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" Tests/Checks.swift -o .build/checks/checks
.build/checks/checks "$@"
xcrun swiftc "${legacy[@]}" -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" "${settings[@]}" \
  FauxFan/CoreClient.swift FauxFan/Monitor.swift FauxFan/StatusMenu.swift FauxFan/QuitFlow.swift \
  Tests/MenuChecks.swift -o .build/checks/menu-checks
.build/checks/menu-checks

# The native Settings window: reading the file, validating a draft, the atomic
# whole-tuple save, the explicit repair, and lazy creation/release on close. The
# fixture writes only inside its own temporary directory and is pointed at a
# socket nothing is listening on, so it can neither reach the real settings file
# nor contact a live core.
xcrun swiftc "${legacy[@]}" -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" "${settings[@]}" \
  FauxFan/CoreClient.swift FauxFan/Monitor.swift FauxFan/SettingsWindow.swift \
  Tests/SettingsChecks.swift -o .build/checks/settings-checks
settings_fixture="$(mktemp -d /tmp/ff-settings.XXXXXX)"
.build/checks/settings-checks --preview-core-socket "$settings_fixture/absent.sock"
rmdir "$settings_fixture"

if [[ "${1:-}" == --sensors ]]; then
  xcrun swiftc "${legacy[@]}" -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" "${settings[@]}" \
    FauxFan/CoreClient.swift FauxFan/Monitor.swift FauxFan/QuitFlow.swift \
    Tests/CoreClientChecks.swift -o .build/checks/client-checks
  directory="$(mktemp -d /tmp/ff-client.XXXXXX)"
  # Fixtures redirect the settings file too, so a read-only run never creates or
  # reads anything under Application Support.
  export FF_CONFIG_DIRECTORY="$directory/settings"
  # A non-default settings file proves the whole path: file -> core -> IPC -> UI.
  mkdir -p "$FF_CONFIG_DIRECTORY"
  cat > "$FF_CONFIG_DIRECTORY/config.json" <<'SETTINGS'
{
  "minimum-hold-seconds" : 180,
  "recovery-celsius" : 66,
  "start-celsius" : 84,
  "version" : 1
}
SETTINGS
  .build/checks/read-only-core "$directory/core.sock" &
  core_pid=$!
  trap 'mv -f "$directory/core.sock.offline" "$directory/core.sock" 2>/dev/null || true; .build/checks/core-probe "$directory/core.sock" 6 >/dev/null 2>&1 || kill "$core_pid" 2>/dev/null || true; wait "$core_pid" || true; rm -f "$directory/core.sock" "$directory/core.sock.lock"; rmdir "$directory"' EXIT
  for _ in {1..100}; do
    [[ ! -S "$directory/core.sock" ]] || break
    sleep 0.05
  done
  .build/checks/client-checks --preview-core-socket "$directory/core.sock"
  wait "$core_pid"
  rm -rf "$directory"
  trap - EXIT
fi
