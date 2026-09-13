# Releases

## v0.4.1 private test

Includes a deterministic async Settings test fix found during v0.4.0 packaging; that earlier tag produced no release assets.

Requires macOS 26 (Tahoe) or later and Xcode 26+ to build. Both the UI and headless core enforce the new minimum. CI and release packaging use native arm64 `macos-26` runners. Older tags retain their original compatibility requirements.

Includes native Settings, Save and Close, state-specific snowflake icons, explicit cooling status, the focus-change/save fix, and the 40°C minimum configurable start temperature. Defaults remain 80°C / 70°C / 120 seconds. The release-to-release benchmark was attempted but refused measurement while Low Power Mode was active; no fresh performance comparison is claimed.

## v0.2.1 private test

Includes the v0.2 CLI and JSON settings, configurable cooling thresholds and minimum hold, live reload, and repeatable CPU/RAM comparisons. Stop the old core before upgrading from v0.1.x: the IPC protocol changed to version 2. Defaults remain 80°C / 70°C / 120 seconds. Packages without distribution credentials remain ad-hoc signed and not notarized.

Before tagging a release, run `python3 scripts/measure-core.py --baseline <previous-release-tag>` on a supported, cool Air using a trusted tag from this clone. Review `.build/core-benchmark/summary.md` with its metadata and raw results; retain those artifacts with the release review. CI tests the measurement tooling, not hardware performance. See [Benchmarks](CONTRIBUTING.md#benchmarks).

## Versioning and review

Use stable SemVer tags: `vMAJOR.MINOR.PATCH` (for example `v0.2.0`). Patch for fixes, minor for new compatible features, major for incompatible changes; while pre-1.0, use minor increments for incompatible changes and call them out. Conventional Commits guide the choice; version bumps and tags are deliberately maintainer-controlled. Prerelease tags are not supported yet.

After CI passes on `main`, review the changes and, when ready to start a release:

```sh
git switch main
git pull --ff-only
git tag -a v0.2.0 -m 'Faux Fan v0.2.0'
git push origin v0.2.0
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
bash scripts/package.sh v0.2.0
```

This builds without launching the app or changing power settings. Outputs are under `dist/v0.2.0/` (ignored by Git); no Git tag or GitHub release is created. To use an existing local Developer ID identity, set `SIGNING_IDENTITY` and `NOTARY_PROFILE` (a stored `notarytool` credential profile), optionally `SIGNING_KEYCHAIN`.

From the downloaded assets' directory:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

Before replacing a running version, reopen its UI and choose **Stop cooling & quit**, or run the installed core's `faux-fan-core stop`. Otherwise its older detached core continues running.

**v0.2.0 bumps the IPC protocol from 1 to 2.** A 0.1.x UI cannot talk to a 0.2.0 core, or the reverse; both sides report the mismatch and name Stop cooling & quit as the fix, so this is a visible failure rather than a silent misread. Stopping the old core before launching the new one is therefore required, not just recommended. Settings files are forward-compatible within the release: the file carries `"version": 1`, and an unrecognised version is reported instead of guessed at. Verify install/launch, supported hardware detection, hide/reopen, safe stopping, and the command line (`faux-fan-core status`, `config show`, `config set`, `config reload`) on a real MacBook Air. Actual administrator authorization and power writes require a deliberate manual acceptance test; CI never performs them.
