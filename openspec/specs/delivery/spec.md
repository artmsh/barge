# delivery Specification

## Purpose

Every commit to main reaches the NAS tested, built from that commit and traceable, without anyone touching the NAS and without restarting the running service.

## Requirements

### Requirement: CI gates on tests
For every push and every same-repository pull request to main, CI SHALL check that the Zig version is 0.17.1 and SHALL run the installer tests, `zig fmt --check` and `zig build test`. It SHALL stop before building if any of them fails.

#### Scenario: Failing test
- **WHEN** a commit fails `zig build test`
- **THEN** nothing is built or installed for it

### Requirement: Cross-build with provenance
CI SHALL cross-build for `arm-linux-musleabi`, CPU `generic+v7a`, with Zig 0.17.1. It SHALL record the commit, the SHA-256, the Zig version, the target and the CPU alongside the binary.

#### Scenario: Inspect an installed release
- **WHEN** an operator reads `/usr/local/bin/barge.json` on the NAS
- **THEN** it names the commit and SHA-256 of the running binary's release

### Requirement: Immutable, ordered releases
Each install SHALL go into its own immutable release directory and SHALL be published by atomically replacing the `current` symlink, keeping `previous`. Installs SHALL hold a lock and SHALL carry a sequence number, and an install whose sequence is not above the recorded high-water mark SHALL be rejected. Existing configuration and state SHALL be left untouched.

#### Scenario: Stale run
- **WHEN** a CI run for an older commit reaches the install step after a newer one has installed
- **THEN** it is skipped and `current` is unchanged

#### Scenario: Interrupted upload
- **WHEN** an upload fails partway
- **THEN** `current` still points to the last complete release

### Requirement: Resilient install
The install SHALL run only for a push to main, and only while that commit is still main's head. Each attempt SHALL probe the NAS over SSH with a 10 s connect timeout. SSH connection failures SHALL be retried from a fresh stage, with 5, 10, 20, 40 and 80 s backoff. The install SHALL exit successfully with `Already installed` when that sequence and SHA are already live. Validation errors SHALL fail at once.

#### Scenario: SSH drop mid-install
- **WHEN** the SSH connection drops during upload
- **THEN** the install retries from a fresh stage and completes

#### Scenario: Pull request
- **WHEN** CI runs for a pull request
- **THEN** it tests and builds but does not install

### Requirement: Install never restarts the service
The install SHALL NOT restart, stop or enable the service. A new binary SHALL become active only through a deliberate `rc-service barge restart`.

#### Scenario: Install while serving
- **WHEN** CI installs a new release
- **THEN** the running barge keeps serving from its original binary
