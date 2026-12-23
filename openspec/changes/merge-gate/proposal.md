## Why

CI checks a commit after `main` has moved, so `main` can hold a commit that fails: since dk 1931 it has failed `zig fmt --check`, which nobody saw until the checks moved to this Mac (dk 2036), and every later commit would have stopped there. The checks also ran on macOS only. The Linux-only half of barge (delegations, kernel handles, squash, xattrs) was tested by hand on the NAS, and a wrong `struct stat` for 64-bit ARM went unnoticed (dk 2088).

## What Changes

- A git hook refuses any move of the local `main` to a commit whose checks fail: commit, merge, fast-forward, rebase, reset, pull, `update-ref`, with or without `--no-verify`. A push to a remote's `main` is checked the same way.
- The checks are one script, `tools/ci/gate.sh`: formatting, linters for Python and shell, the specs, a build for each target, and every automated test. The tests run on the Mac and in a local Linux 6.12 guest, there both as 64-bit ARM and as the NAS's 32-bit ARM build. A run in which no test passed fails.
- CI on a move of `main` runs the same script before it builds the artifact. The forge's workflow keeps the installer's tests with Linux tools, for pushes and pull requests, and installs nothing.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `delivery`: a new requirement for the gate; "CI gates on tests" and "Resilient install" name the same checks and the local hook that replaced the runner.

## Impact

- `hooks/` (`gate`, `pre-push`, `reference-transaction`, `ci.conf`), `tools/ci/gate.sh`, `tools/ci/check.sh`, `tools/vm/`, `ruff.toml`.
- The Mac needs QEMU and uv. The first run downloads Alpine packages for the guest.
- docs/GUIDE.md, README.md and docs/features.md (*Maintaining barge*).
