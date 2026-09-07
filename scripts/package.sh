#!/bin/bash
# Build an Apple Silicon release ZIP without touching the running app or power settings.
set -euo pipefail
tag="${1:-}"
if [[ ! "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
   [[ $# -gt 2 || ( $# -eq 2 && "${2:-}" != --check-tag ) ]]; then
  echo 'Usage: bash scripts/package.sh vX.Y.Z [--check-tag]' >&2
  exit 2
fi
[[ "${2:-}" != --check-tag ]] || exit 0
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
version="${tag#v}"
identity="${SIGNING_IDENTITY:--}"
profile="${NOTARY_PROFILE:-}"
if [[ "$identity" != - && "$identity" != 'Developer ID Application: '* ]]; then
  echo 'Distribution signing requires a Developer ID Application identity (not Apple Development).' >&2
  exit 2
fi
if [[ "$identity" != - && -z "$profile" ]] || [[ "$identity" == - && -n "$profile" ]]; then
  echo 'Provide both SIGNING_IDENTITY and NOTARY_PROFILE, or neither for an ad-hoc build.' >&2
  exit 2
fi

output="$PWD/dist/$tag"
derived="$PWD/.build/distribution"
app="$derived/Build/Products/Release/Faux Fan.app"
archive="FauxFan-$version-macos-arm64.zip"
mkdir -p "$output"
xcodebuild -project FauxFan.xcodeproj -scheme FauxFan -configuration Release \
  -derivedDataPath "$derived" MARKETING_VERSION="$version" \
  CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
  build > "$output/build.log" 2>&1 || { cat "$output/build.log"; exit 1; }

sign=(--force --sign "$identity")
notary=(--keychain-profile "$profile")
if [[ -n "${SIGNING_KEYCHAIN:-}" ]]; then
  sign+=(--keychain "$SIGNING_KEYCHAIN")
  notary+=(--keychain "$SIGNING_KEYCHAIN")
fi
notarized=no
if [[ "$identity" != - ]]; then
  sign+=(--options runtime --timestamp)
else
  sign+=(--timestamp=none)
fi
codesign "${sign[@]}" "$app/Contents/MacOS/faux-fan-core"
codesign "${sign[@]}" "$app"
codesign --verify --deep --strict "$app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == "$version" ]]
[[ "$(lipo -archs "$app/Contents/MacOS/Faux Fan")" == arm64 ]]
[[ "$(lipo -archs "$app/Contents/MacOS/faux-fan-core")" == arm64 ]]
ditto -c -k --sequesterRsrc --keepParent "$app" "$output/$archive"
if [[ -n "$profile" ]]; then
  xcrun notarytool submit "$output/$archive" "${notary[@]}" --wait --timeout 20m
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute --verbose=2 "$app"
  rm "$output/$archive"
  ditto -c -k --sequesterRsrc --keepParent "$app" "$output/$archive"
  notarized=yes
fi
{
  printf 'Version: %s\nCommit: %s\nArchitecture: arm64\nMinimum macOS: 13\n' "$version" "$(git rev-parse HEAD)"
  printf 'Signing: %s\nNotarized: %s\n' "$identity" "$notarized"
  xcodebuild -version
} > "$output/build-info.txt"
(
  cd "$output"
  shasum -a 256 "$archive" build-info.txt > SHA256SUMS.txt
)
echo "Packaged $output/$archive (notarized: $notarized)"
