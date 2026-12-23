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

### Requirement: A range reaches the last byte
A lock SHALL cover every byte from its offset for its length, up to the largest offset there is, and one whose length is all ones SHALL cover the file to its end, however it grows. A range of length 0, or one whose offset and length add up to more than 2^64 - 1, SHALL get NFS4ERR_INVAL.

#### Scenario: Locks at the end of the offsets
- **WHEN** a client locks to the end of the file from offset 2^64 - 1
- **THEN** another client's lock of that range answers NFS4ERR_DENIED, and one on the byte before it succeeds

### Requirement: A lock stateid belongs to one open
The locks a lock-owner takes under two opens of a file SHALL have two stateids, each with the access and the life of its own open (RFC 8881 §8.2.1). A byte SHALL have at most one lock of one lock-owner: a new lock or an unlock SHALL replace what the owner holds there under either.

#### Scenario: One owner, a reading and a writing open
- **GIVEN** a lock-owner has a lock under a read-only open and one under a read-write open of the same file
- **WHEN** the client writes with the stateid of the second
- **THEN** WRITE succeeds

### Requirement: LOCKT refuses what LOCK refuses
LOCKT of a directory SHALL get NFS4ERR_ISDIR, of a symbolic link NFS4ERR_SYMLINK, and of any other object that is no regular file or named attribute NFS4ERR_WRONG_TYPE.

#### Scenario: LOCKT of a directory
- **WHEN** a client sends LOCKT for a directory
- **THEN** barge answers NFS4ERR_ISDIR

### Requirement: Seqids of stateids are checked everywhere
A stateid with a seqid it had before SHALL get NFS4ERR_OLD_STATEID, and one with a seqid it has not had yet NFS4ERR_BAD_STATEID, also in FREE_STATEID and for the stateid of a delegation. A revoked delegation SHALL answer NFS4ERR_DELEG_REVOKED whatever the seqid.

#### Scenario: FREE_STATEID after another LOCK
- **WHEN** a client frees a lock stateid with the seqid from before its last LOCKU
- **THEN** barge answers NFS4ERR_OLD_STATEID and keeps the state
