#!/bin/bash
set -euo pipefail
output="${TARGET_BUILD_DIR}/${EXECUTABLE_FOLDER_PATH}/faux-fan-core"
mkdir -p "$(dirname "$output")"
xcrun clang -std=c11 -Os -Wall -Wextra -Werror -arch arm64 \
  -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" -I "${SRCROOT}/FauxFan" \
  "${SRCROOT}/Core/main.c" "${SRCROOT}/FauxFan/SMC.c" \
  "${SRCROOT}/FauxFan/CoreSupport.c" "${SRCROOT}/FauxFan/CoreIPC.c" \
  "${SRCROOT}/FauxFan/ThermalPolicy.c" -framework CoreFoundation -framework IOKit -o "$output"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$output"
fi
