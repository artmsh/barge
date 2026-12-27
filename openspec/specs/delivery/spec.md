# delivery Specification

## Purpose

Every commit to main reaches the NAS tested, built from that commit and traceable, without anyone touching the NAS and without restarting the running service.

## Requirements

### Requirement: CI gates on tests
For every move of the local `main`, CI SHALL check that the Zig version is 0.17.1 and SHALL run the merge gate's checks and the installer tests. It SHALL stop before building the NAS artifact if any of them fails. The installer tests SHALL run with Linux tools as well as on macOS.

#### Scenario: Failing test
- **WHEN** a commit fails a unit test
- **THEN** nothing is built or installed for it

### Requirement: Cross-build with provenance
CI SHALL cross-build for `arm-linux-musleabi`, CPU `generic+v7a`, with Zig 0.17.1. It SHALL record the commit, the SHA-256, the Zig version, the target and the CPU alongside the binary.

#### Scenario: Inspect an installed release
- **WHEN** an operator reads `/usr/local/bin/barge.json` on the NAS
- **THEN** it names the commit and SHA-256 of the running binary's release

### Requirement: Immutable, ordered releases
Each install SHALL hold the deploy lock, reject sequences at or below the high-water mark, and publish an immutable release by atomically replacing `current`, keeping `previous`. After publication under the lock it SHALL prune obsolete releases while retaining both targets and the running release. It SHALL preserve configuration and state.

#### Scenario: Stale run
- **WHEN** a CI run for an older commit reaches the install step after a newer one has installed
- **THEN** it is skipped and `current` is unchanged

#### Scenario: Interrupted upload
- **WHEN** an upload fails partway
- **THEN** `current` still points to the last complete release

#### Scenario: Service still on an older release
- **WHEN** several installs complete without activation
- **THEN** the running binary and the rollback target remain available and obsolete releases are removed

### Requirement: Resilient install
The install SHALL run only after a move of the local `main` whose checks passed, and only while that commit is still main's head. Each attempt SHALL probe the NAS over SSH with a 10 s connect timeout. SSH connection failures SHALL be retried from a fresh stage, with 5, 10, 20, 40 and 80 s backoff. The install SHALL exit successfully with `Already installed` when that sequence and SHA are already live. Validation errors SHALL fail at once.

#### Scenario: SSH drop mid-install
- **WHEN** the SSH connection drops during upload
- **THEN** the install retries from a fresh stage and completes

#### Scenario: Main moves on during the checks
- **WHEN** `main` has moved to a newer commit by the time a commit's checks have passed
- **THEN** the older commit is not installed, and the newer one is once its own checks pass

#### Scenario: Pull request
- **WHEN** a pull request is opened or changed on the forge
- **THEN** nothing is built or installed for it before the local `main` moves to it

### Requirement: Install never restarts the service
The install SHALL NOT restart, stop or enable the service. A new binary SHALL become active only through a deliberate `rc-service barge restart`.

#### Scenario: Install while serving
- **WHEN** CI installs a new release
- **THEN** the running barge keeps serving from its original binary

### Requirement: Merge gate
A git hook SHALL refuse to move the local `main` to a commit whose checks fail, whatever command moves it, and `--no-verify` SHALL NOT skip it. A push to a remote's `main` SHALL pass the same checks. A commit whose tree has passed SHALL NOT be checked again. Moving `main` back to one of its ancestors SHALL be allowed without a check.

#### Scenario: Red test on a branch
- **WHEN** a branch with a failing test is merged into `main`, by a merge commit or a fast-forward
- **THEN** the merge fails, `main` stays where it was, and the output names the failed step

#### Scenario: Two branches that fail together
- **WHEN** two branches each pass, and the merge of the second fails a check
- **THEN** the second merge is refused

### Requirement: What the gate checks
The gate SHALL run `zig fmt --check`, linters for the Python and shell code, validation of the specs, and a build for macOS, 64-bit ARM Linux and the NAS's target. It SHALL run every automated test on macOS and on Linux 6.12, those through the Linux NFS client on the latter only, and the unit and wire tests also as the NAS's own 32-bit ARM ReleaseSafe build.

#### Scenario: A missing tool
- **WHEN** a tool the checks need is not installed
- **THEN** its step fails and the move is refused, rather than the step being skipped

### Requirement: Nothing run is not a pass
A test run of the gate in which no test passed SHALL count as failed, whatever its exit code.

#### Scenario: Nothing ran
- **WHEN** a test run finds no test, skips all of them, or runs in a Linux guest that did not boot
- **THEN** its step fails and the move is refused

### Requirement: Bounded build cache
The Zig cache that the gate and CI build in SHALL be emptied at the start of a run once it has passed 3 GB.

#### Scenario: Many commits later
- **WHEN** the gate starts and its cache holds more than 3 GB
- **THEN** the cache is empty before the first build

### Requirement: A superseded install has a result of its own
An install that the NAS rejects because its sequence is not above the high-water mark SHALL end with exit code 3, on the NAS and in CI. It SHALL NOT be reported as deployed, and its sequence SHALL NOT be recorded as used.

#### Scenario: The NAS is ahead
- **WHEN** a manual install has taken the NAS past the sequence CI has recorded
- **THEN** CI's next install changes nothing on the NAS, exits 3, names the file to put the NAS's sequence in, and leaves the recorded sequence as it was
