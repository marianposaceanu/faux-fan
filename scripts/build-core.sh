#!/bin/bash
set -euo pipefail
output="${TARGET_BUILD_DIR}/${EXECUTABLE_FOLDER_PATH}/faux-fan-core"
mkdir -p "$(dirname "$output")"
# Keep the resident process optimized even when debugging the optional UI.
xcrun swiftc -swift-version 5 -Osize -whole-module-optimization \
  -target "arm64-apple-macosx${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
  "${SRCROOT}/Core/"*.swift "${SRCROOT}/FauxFan/SystemAccess.swift" \
  "${SRCROOT}/FauxFan/CoreIPC.swift" "${SRCROOT}/FauxFan/ThermalPolicy.swift" -o "$output"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$output"
fi
