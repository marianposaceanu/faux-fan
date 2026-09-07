# Releases

## Versioning and review

Use stable SemVer tags: `vMAJOR.MINOR.PATCH` (for example `v0.1.0`). Patch for fixes, minor for new compatible features, major for incompatible changes; while pre-1.0, use minor increments for incompatible changes and call them out. Conventional Commits guide the choice; version bumps and tags are deliberately maintainer-controlled. Prerelease tags are not supported yet.

After CI passes on `main`, review the changes and, when ready to start a release:

```sh
git switch main
git pull --ff-only
git tag -a v0.1.0 -m 'Faux Fan v0.1.0'
git push origin v0.1.0
```

The Release workflow validates the tag is on `main`, runs tests, builds an arm64 Release app, stamps its version from the tag and build number from the workflow run, and creates a **draft** GitHub release. Assets include the ZIP, SHA-256 checksums, and build/signing metadata. Review the generated notes and test the downloaded app on supported hardware before manually publishing the draft. No automatic updater is installed.

A manual workflow run accepts an existing tag for recovery. Reruns can replace draft assets, never published assets. Do not move published tags; make a new patch release instead. Review draft notes again after a rerun. CI does not configure branch protection or require approvals on your behalf.

## Signing and notarization

Without secrets, packages are **ad-hoc signed and not notarized**. They are private test builds and Gatekeeper may block downloads; building from source is preferable. Do not disable Gatekeeper globally.

For Developer ID distribution, configure all six GitHub Actions repository secrets:

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE_P12` | Base64-encoded Developer ID Application certificate **and private key**, exported as .p12 |
| `MACOS_CERTIFICATE_PASSWORD` | Password protecting the .p12 |
| `MACOS_SIGNING_IDENTITY` | Full `Developer ID Application: Name (TEAMID)` identity |
| `APPLE_ID` | Apple account with access to that developer team |
| `APPLE_APP_PASSWORD` | Apple app-specific password for notarization |
| `APPLE_TEAM_ID` | Apple Developer team ID |

Partial credentials fail rather than silently producing an unsigned distribution. Signing uses an ephemeral keychain removed in an always-run cleanup step. The helper is signed before the app, hardened runtime and timestamps are enabled, and the workflow submits, staples, validates, and repackages the notarized app. Signing credentials must never be committed. Notarization does not change the app's documented account-wide sudoers permission model.

## Local packaging

```sh
bash scripts/package.sh v0.1.0
```

This builds without launching the app or changing power settings. Outputs are under `dist/v0.1.0/` (ignored by Git); no Git tag or GitHub release is created. To use an existing local Developer ID identity, set `SIGNING_IDENTITY` and `NOTARY_PROFILE` (a stored `notarytool` credential profile), optionally `SIGNING_KEYCHAIN`.

From the downloaded assets' directory:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

Before replacing a running version, reopen its UI and choose **Stop cooling & quit**. Otherwise its older detached core continues running. Verify install/launch, supported hardware detection, hide/reopen, and safe stopping on a real MacBook Air. Actual administrator authorization and power writes require a deliberate manual acceptance test; CI never performs them.
