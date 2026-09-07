#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p .build/checks
shared=(FauxFan/SystemAccess.swift FauxFan/CoreIPC.swift FauxFan/ThermalPolicy.swift)
core=(Core/CoolingEngine.swift Core/CoreServer.swift Core/Main.swift)
ui=(FauxFan/PowerControl.swift FauxFan/Hardware.swift)

# Every test binary excludes real power writes at compile time.
xcrun swiftc -swift-version 5 -D CORE_TESTING FauxFan/SystemAccess.swift Tests/SystemAccessChecks.swift -o .build/checks/system-checks
.build/checks/system-checks
xcrun swiftc -swift-version 5 -D CORE_TESTING "${shared[@]}" Core/CoolingEngine.swift Tests/EngineChecks.swift -o .build/checks/engine-checks
.build/checks/engine-checks
xcrun swiftc -swift-version 5 -Osize -D CORE_TESTING "${shared[@]}" "${core[@]}" -o .build/checks/swift-core
python3 Tests/CoreIntegrationTests.py .build/checks/swift-core

# Safe real-hardware fixture: explicit isolated socket, no preferences or power writes.
xcrun swiftc -swift-version 5 -Osize -whole-module-optimization -D CORE_READ_ONLY "${shared[@]}" "${core[@]}" -o .build/checks/read-only-core
xcrun swiftc -swift-version 5 -D CORE_READ_ONLY "${shared[@]}" Tests/CoreProbe.swift -o .build/checks/core-probe
xcrun swiftc -swift-version 5 -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" Tests/Checks.swift -o .build/checks/checks
.build/checks/checks "$@"
xcrun swiftc -swift-version 5 -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" \
  FauxFan/CoreClient.swift FauxFan/Monitor.swift FauxFan/StatusMenu.swift Tests/MenuChecks.swift -o .build/checks/menu-checks
.build/checks/menu-checks

if [[ "${1:-}" == --sensors ]]; then
  xcrun swiftc -swift-version 5 -D CORE_READ_ONLY "${shared[@]}" "${ui[@]}" \
    FauxFan/CoreClient.swift FauxFan/Monitor.swift Tests/CoreClientChecks.swift -o .build/checks/client-checks
  directory="$(mktemp -d /tmp/ff-client.XXXXXX)"
  .build/checks/read-only-core "$directory/core.sock" &
  core_pid=$!
  trap '.build/checks/core-probe "$directory/core.sock" 6 >/dev/null 2>&1 || true; wait "$core_pid" || true; rm -f "$directory/core.sock.lock"; rmdir "$directory"' EXIT
  for _ in {1..100}; do
    [[ ! -S "$directory/core.sock" ]] || break
    sleep 0.05
  done
  .build/checks/client-checks --preview-core-socket "$directory/core.sock"
  wait "$core_pid"
  rm -f "$directory/core.sock.lock"
  rmdir "$directory"
  trap - EXIT
fi
