## ADDED Requirements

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
