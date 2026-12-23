## MODIFIED Requirements

### Requirement: CI gates on tests
For every move of the local `main`, CI SHALL check that the Zig version is 0.17.1 and SHALL run the merge gate's checks and the installer tests. It SHALL stop before building the NAS artifact if any of them fails. The installer tests SHALL run with Linux tools as well as on macOS.

#### Scenario: Failing test
- **WHEN** a commit fails a unit test
- **THEN** nothing is built or installed for it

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
