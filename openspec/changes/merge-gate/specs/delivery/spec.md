## ADDED Requirements

### Requirement: Merge gate
A git hook SHALL refuse to move the local `main` to a commit whose checks fail, whatever command moves it, and `--no-verify` SHALL NOT skip it. A push to a remote's `main` SHALL pass the same checks. A commit whose tree has passed SHALL NOT be checked again. Moving `main` back to one of its ancestors SHALL be allowed without a check.

#### Scenario: Red test on a branch
- **WHEN** a branch with a failing test is merged into `main`, by a merge commit or a fast-forward
- **THEN** the merge fails, `main` stays where it was, and the output names the failed step

#### Scenario: Two branches that fail together
- **WHEN** two branches each pass, and the merge of the second fails a check
- **THEN** the second merge is refused

### Requirement: What the gate checks
The gate SHALL run `zig fmt --check`, linters for the Python and shell code, validation of the specs, and a build for macOS, 64-bit ARM Linux and the NAS's target. It SHALL run every automated test on macOS and on Linux 6.12, and the unit tests also as the NAS's own 32-bit ARM build.

#### Scenario: A missing tool
- **WHEN** a tool the checks need is not installed
- **THEN** its step fails and the move is refused, rather than the step being skipped

## MODIFIED Requirements

### Requirement: CI gates on tests
For every move of the local `main`, CI SHALL check that the Zig version is 0.17.1 and SHALL run the merge gate's checks and the installer tests. It SHALL stop before building the NAS artifact if any of them fails.

#### Scenario: Failing test
- **WHEN** a commit fails `zig build test`
- **THEN** nothing is built or installed for it
