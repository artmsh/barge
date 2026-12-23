## ADDED Requirements

### Requirement: Every start has a larger number
Client ids, stateids and the write verifier SHALL carry a number for the start of barge that made them, larger than that of any earlier start on the same state directory: the clock's seconds, or one more than the last number when the clock is not past it. barge SHALL keep the number in `barge.boot` in its working directory and SHALL have it on disk before it answers the first client. If it cannot be written, barge SHALL NOT start. A missing or unreadable number SHALL count as none.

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

## MODIFIED Requirements

### Requirement: Grace period only when needed
After a restart with at least one client record, barge SHALL hold a grace period of one lease, or of the lease written in `barge.deny` if that is longer. With no records there SHALL be no grace period. The grace period SHALL end early once every recorded client has sent RECLAIM_COMPLETE. For a recorded client that itself restarts during grace, the RECLAIM_COMPLETE of its new instance SHALL count.

#### Scenario: No recorded clients
- **WHEN** barge starts with an empty `barge.clients/`
- **THEN** there is no grace period

#### Scenario: All clients reclaimed
- **WHEN** every recorded client sends RECLAIM_COMPLETE 10 s after start
- **THEN** the grace period ends then

#### Scenario: Recorded client restarts while it reclaims
- **GIVEN** the only recorded client has a session but has not sent RECLAIM_COMPLETE
- **WHEN** it comes back with another verifier, creates a session and sends RECLAIM_COMPLETE
- **THEN** the grace period ends then

### Requirement: Reclaim only by recorded clients
During grace and before its RECLAIM_COMPLETE, a recorded client SHALL be able to reclaim its opens, and its read delegations, with OPEN CLAIM_PREVIOUS. A reclaim from an unrecorded client during grace SHALL get NFS4ERR_RECLAIM_BAD. A reclaim outside grace SHALL get NFS4ERR_NO_GRACE. CLAIM_DELEGATE_PREV and CLAIM_DELEG_PREV_FH SHALL get NFS4ERR_NOTSUPP, also during grace.

#### Scenario: Unknown client reclaims during grace
- **WHEN** a client with no record sends OPEN CLAIM_PREVIOUS during grace
- **THEN** barge answers RECLAIM_BAD

#### Scenario: Reclaim with no grace
- **WHEN** a client sends OPEN CLAIM_PREVIOUS and no grace period is in force
- **THEN** barge answers NO_GRACE

### Requirement: Only deny-read opens wait for grace
During grace, a new OPEN from a client that has sent RECLAIM_COMPLETE SHALL be allowed unless it denies reads, or unless the previous instance left `barge.deny`. In those two cases it SHALL get NFS4ERR_GRACE. Before granting its first deny-read open, barge SHALL durably write `barge.deny` with the lease, also over one that an instance with a shorter lease left. barge SHALL remove the file after grace once no open denies reads.

#### Scenario: Ordinary open during grace
- **GIVEN** no `barge.deny` at start
- **WHEN** a client that has sent RECLAIM_COMPLETE opens a file with deny NONE during grace
- **THEN** the OPEN succeeds

#### Scenario: Earlier deny-read open recorded
- **GIVEN** `barge.deny` exists at start and a client record exists
- **WHEN** a client sends a new OPEN during grace
- **THEN** it answers NFS4ERR_GRACE

#### Scenario: Lease made longer
- **GIVEN** barge ran with a lease of 30 s, with a deny-read open, and starts again with one of 90 s
- **WHEN** the client reclaims that open
- **THEN** `barge.deny` holds 90
