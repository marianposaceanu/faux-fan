#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p .build/checks
sources=(FauxFan/SystemAccess.swift FauxFan/CoreIPC.swift FauxFan/ThermalPolicy.swift
  Core/CoolingEngine.swift Core/CoreServer.swift Experiments/AsyncCore.swift)
flags=(-swift-version 5 -Osize -whole-module-optimization)
xcrun swiftc "${flags[@]}" -D CORE_TESTING "${sources[@]}" Tests/AsyncChecks.swift -o .build/checks/async-checks
.build/checks/async-checks
xcrun swiftc "${flags[@]}" -D CORE_TESTING -D ASYNC_CORE_EXECUTABLE "${sources[@]}" -o .build/checks/async-core
python3 Tests/CoreIntegrationTests.py .build/checks/async-core --concurrent
xcrun swiftc "${flags[@]}" -D CORE_READ_ONLY -D ASYNC_CORE_EXECUTABLE "${sources[@]}" -o .build/checks/async-read-only-core
echo 'Async read-only fixture built; production app/core unchanged.'
