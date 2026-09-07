# Contributing

Requires Apple Silicon, macOS 13+, Xcode 16+, and Python 3 for repository checks. The app has no third-party runtime dependencies. Choose your own development signing team locally; do not commit personal Xcode state or credentials.

## Conventional Commits

Enable the checked-in commit-message hook once per clone:

```sh
git config core.hooksPath .githooks
```

Use `type(scope): description` (scope optional), at most 100 characters:

```text
feat(menu): add a sensor submenu
fix(core): preserve manually enabled low power mode
perf(core): coalesce hidden polling timers
ci: validate release packages
```

Allowed types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`, `revert`. Use `!` and a `BREAKING CHANGE:` footer for incompatible changes. Use a conventional PR title too; CI checks it and all non-merge commit headers in the change. Squash merging is recommended. Hooks are local and bypassable; CI is the shared check, not a branch-protection rule.

## Checks

```sh
python3 -m unittest discover -s Tests -p '*Tests.py'
python3 scripts/check-commits.py --range HEAD
bash scripts/check.sh
```

CI runs repository checks on Linux and hardware-independent Swift tests plus unsigned Debug/Release builds on an Apple Silicon macOS runner. Python exercises the isolated core's socket/lifecycle contract. Failures retain diagnostic logs for seven days. Actions are pinned to commit hashes; Dependabot proposes weekly updates. Private-repository Actions usage counts against the owner's plan.

For hardware checks use `bash scripts/check.sh --sensors` (read-only). For UI changes, inspect the native menu using the documented preview fixtures. Never exercise real power writes or administrator setup as an automated test. Changes to the thermal policy, authorization, and ownership/restoration need explicit safety review.

The shared scheme is `FauxFan`; tests run through `scripts/check.sh`, not an XCTest target. See [README](README.md) for build commands, architecture, and preview modes, and [RELEASING](RELEASING.md) for distribution.
