## MODIFIED Requirements

### Requirement: Every start has a larger number
Client ids, stateids and the write verifier SHALL carry the larger of clock seconds and one more than the previous boot number. A missing or unreadable number counts as none. Before serving clients barge SHALL persist the decimal line in `barge.boot` in its working directory, truncating any stale tail. It SHALL fail startup if persistence fails or the 32-bit counter is exhausted.

#### Scenario: Restart within the same second
- **WHEN** barge is killed and started again within one second
- **THEN** a client id or stateid of the first instance is refused, and WRITE returns another verifier

#### Scenario: Clock set back
- **WHEN** barge starts with a clock that is behind the last start
- **THEN** its write verifier differs from every earlier one

#### Scenario: First start of a version that keeps the number
- **GIVEN** a state directory with `barge.key` and `barge.clients/` but no `barge.boot`
- **WHEN** barge starts
- **THEN** it creates `barge.boot`, and recorded clients reclaim as before

#### Scenario: A stale tail
- **WHEN** the persisted line is followed by junk
- **THEN** the new line replaces all contents and the next restart advances again

#### Scenario: Number exhausted
- **WHEN** the last boot number was 4294967295
- **THEN** startup fails without changing the file
