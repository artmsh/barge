# locking Specification

## Purpose

Byte-range locking between NFS clients, so that databases, mail stores and media scanners can run on the shares.

## Requirements

### Requirement: Byte-range lock operations
barge SHALL implement LOCK, LOCKT and LOCKU, with OPEN_DOWNGRADE, TEST_STATEID and FREE_STATEID for the stateids involved.

#### Scenario: Conflicting write locks
- **WHEN** two clients request overlapping write locks
- **THEN** the second LOCK answers NFS4ERR_DENIED, and LOCKT reports the holder's range

### Requirement: POSIX locking advertised
OPEN SHALL set `OPEN4_RESULT_LOCKTYPE_POSIX` in its result flags.

#### Scenario: fcntl on Linux
- **WHEN** a process on a Linux mount calls `fcntl(F_SETLK)`
- **THEN** the call reaches barge instead of failing with ENOLCK

### Requirement: Lock stateids accepted for I/O
READ, WRITE and COPY SHALL accept a lock stateid in place of an open stateid.

#### Scenario: Locked writer
- **WHEN** a process holding a lock writes, and the client sends the lock stateid with WRITE
- **THEN** WRITE succeeds

### Requirement: Locks order NFS clients only
Locks SHALL be held inside barge and SHALL NOT be applied to the filesystem. Blocking locks SHALL be left to the client to poll.

#### Scenario: NAS-local process
- **WHEN** a process on the NAS locks a file that an NFS client also locks
- **THEN** neither lock blocks the other

### Requirement: New locks wait for grace
A non-reclaim LOCK SHALL get NFS4ERR_GRACE during the grace period, and also before the client's RECLAIM_COMPLETE. restart-recovery sets the rules for OPEN, which is refused in fewer cases.

#### Scenario: Lock just after restart
- **WHEN** a client sends a new LOCK during the grace period
- **THEN** barge answers NFS4ERR_GRACE, and the same LOCK succeeds once grace has ended and the client has sent RECLAIM_COMPLETE
