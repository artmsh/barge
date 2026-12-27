## MODIFIED Requirements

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
