#!/bin/bash
set -euo pipefail
output="${TARGET_BUILD_DIR}/${EXECUTABLE_FOLDER_PATH}/faux-fan-core"
mkdir -p "$(dirname "$output")"
# Keep the resident process optimized even when debugging the optional UI.
# The core builds in Swift 6 language mode; the UI target's SWIFT_VERSION is 5.
xcrun swiftc -swift-version 6 -strict-concurrency=complete -Osize -whole-module-optimization \
  -target "arm64-apple-macosx${MACOSX_DEPLOYMENT_TARGET:-26.0}" \
  "${SRCROOT}/Core/"*.swift "${SRCROOT}/FauxFan/SystemAccess.swift" \
  "${SRCROOT}/FauxFan/CoreIPC.swift" "${SRCROOT}/FauxFan/ThermalPolicy.swift" -o "$output"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$output"
fi
