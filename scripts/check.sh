#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p .build/checks
xcrun clang -Wall -Wextra -Werror Tests/SMCChecks.c -framework IOKit -framework CoreFoundation -o .build/checks/smc-checks
.build/checks/smc-checks
objects=()
for source in SMC CoreSupport CoreIPC ThermalPolicy; do
  xcrun clang -std=c11 -Wall -Wextra -Werror -c "FauxFan/$source.c" -o ".build/checks/$source.o"
  objects+=(".build/checks/$source.o")
done
# Build safe, opt-in integration/memory tools without starting a core.
xcrun clang -std=c11 -Os -Wall -Wextra -Werror -I FauxFan Tests/ReadOnlyCore.c \
  "${objects[@]}" -framework CoreFoundation -framework IOKit -o .build/checks/read-only-core
xcrun clang -std=c11 -Wall -Wextra -Werror -I FauxFan Tests/CoreProbe.c \
  .build/checks/CoreIPC.o -o .build/checks/core-probe
for test in PolicyChecks CoreChecks CoreIntegration; do
  xcrun clang -std=c11 -Wall -Wextra -Werror -I FauxFan "Tests/$test.c" \
    .build/checks/CoreIPC.o .build/checks/ThermalPolicy.o -framework CoreFoundation -o ".build/checks/$test"
  ".build/checks/$test"
done
xcrun swiftc -swift-version 5 -import-objc-header FauxFan/Bridge.h \
  FauxFan/ThermalPolicy.swift FauxFan/PowerControl.swift FauxFan/Hardware.swift \
  Tests/Checks.swift "${objects[@]}" -framework IOKit -o .build/checks/checks
.build/checks/checks "$@"
xcrun swiftc -swift-version 5 -import-objc-header FauxFan/Bridge.h \
  FauxFan/ThermalPolicy.swift FauxFan/PowerControl.swift FauxFan/Hardware.swift \
  FauxFan/CoreClient.swift FauxFan/Monitor.swift FauxFan/StatusMenu.swift Tests/MenuChecks.swift \
  "${objects[@]}" -framework IOKit -o .build/checks/menu-checks
.build/checks/menu-checks
