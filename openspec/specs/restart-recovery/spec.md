# restart-recovery Specification

## Purpose

Restarting barge without breaking mounts. Handles stay valid, the port is rebound at once, known clients reclaim their state, and nobody waits out a grace period that no one needs.

## Requirements

### Requirement: Persistent server key
On first start, barge SHALL create a 16-byte key file `barge.key`, mode 0600, in its working directory, and SHALL reuse it on every later start.

#### Scenario: First start
- **WHEN** barge starts in a directory without `barge.key`
- **THEN** it creates the file with 16 random bytes and mode 0600

### Requirement: Immediate rebind
The listener SHALL set `SO_REUSEADDR` and SHALL NOT set `SO_REUSEPORT`.

#### Scenario: Restart with connections in TIME_WAIT
- **WHEN** barge restarts while old connections are in TIME_WAIT
- **THEN** it binds the port at once

#### Scenario: Second instance on the same port
- **WHEN** a second barge starts on a port the first still holds
- **THEN** the second fails to bind, rather than sharing the port

### Requirement: Client records
Before an owner's first open or lock is granted, barge SHALL durably write a record `barge.clients/<md5 of owner>`: a temporary file, fsync, rename, then fsync of the directory. Clients that never hold state SHALL write no record. If the write fails, the OPEN SHALL answer NFS4ERR_SERVERFAULT.

#### Scenario: Anonymous-stateid reader
- **WHEN** a client reads only with the anonymous stateid
- **THEN** no record is written for it

#### Scenario: Record write fails
- **WHEN** the record cannot be written
- **THEN** the OPEN answers SERVERFAULT and no state is granted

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

### Requirement: Unfinished reclaimers purged after grace
When grace ends, clients that were recorded but did not finish reclaiming SHALL be released, and their records removed.

#### Scenario: Client never returns
- **WHEN** a recorded client does not reconnect before grace ends
- **THEN** its record is removed from `barge.clients/`

### Requirement: Reclaimed delegations are granted already recalled
A reclaimed delegation SHALL be granted with the recall flag set in the OPEN reply, so the client returns it and revalidates against changes made during the outage. If the client does not return it, it SHALL be revoked a lease later. Delegation and revocation state SHALL NOT persist across restarts. Stateids from an earlier boot SHALL get NFS4ERR_BAD_STATEID.

#### Scenario: File rewritten during the outage
- **WHEN** a client reclaims a delegation for a file changed while barge was down
- **THEN** the OPEN reply marks it recalled, the client returns it, and the client reads the new content

### Requirement: New state waits for the client's reclaim
A non-reclaim OPEN or LOCK from a client that has not sent RECLAIM_COMPLETE SHALL get NFS4ERR_GRACE.

#### Scenario: Open before RECLAIM_COMPLETE
- **WHEN** a client sends a new OPEN before its RECLAIM_COMPLETE
- **THEN** barge answers NFS4ERR_GRACE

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

### Requirement: Restart announced to clients
SEQUENCE SHALL carry `SEQ4_STATUS_RESTART_RECLAIM_NEEDED` to a recorded client, Macs included, whose first EXCHANGE_ID arrives during grace, until that client's RECLAIM_COMPLETE (RFC 8881 §18.46.3).

#### Scenario: Linux client after restart
- **WHEN** a recorded Linux client reconnects to the restarted barge during grace
- **THEN** its SEQUENCE replies carry RESTART_RECLAIM_NEEDED until its RECLAIM_COMPLETE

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
