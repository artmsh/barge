# write-path Specification

## Purpose

Creating, writing, renaming, linking and deleting files from Mac and Linux clients, with honest durability and error reporting, so the NAS can be the primary copy and not a read cache.

## Requirements

### Requirement: Writes need a writable export
Mutating operations, OPEN for create or write, COMMIT, and writes to named attributes SHALL be allowed only when single-tree mode sets `BARGE_WRITABLE`, or when the matched exports-table rule is `rw`. Otherwise they SHALL answer NFS4ERR_ROFS. Mutating operations include WRITE, CREATE, REMOVE, RENAME, LINK, SETATTR, COPY, ALLOCATE, DEALLOCATE and CLONE.

#### Scenario: Read-only rule
- **GIVEN** an export whose rule for the client is `ro`
- **WHEN** the client sends WRITE, CREATE, REMOVE, RENAME, LINK or SETATTR
- **THEN** barge answers NFS4ERR_ROFS

### Requirement: Cross-export rename and link refused
RENAME and LINK whose source and target lie in different exports SHALL answer NFS4ERR_XDEV.

#### Scenario: mv between shares
- **WHEN** a client renames a file from one export into another
- **THEN** barge answers NFS4ERR_XDEV

### Requirement: Stable writes are durable on reply
A WRITE asked as `DATA_SYNC4` or `FILE_SYNC4` SHALL fsync before replying and SHALL report `FILE_SYNC4`. COMMIT SHALL fsync the whole file.

#### Scenario: FILE_SYNC write
- **WHEN** a client sends WRITE with `FILE_SYNC4`
- **THEN** the data is on disk when the reply is sent, and the reply says `FILE_SYNC4`

### Requirement: Unstable writes start writeback
On Linux, an `UNSTABLE4` WRITE SHALL start asynchronous writeback of the written range, without waiting for it, so that disk flushing overlaps the network transfer.

#### Scenario: Streaming copy
- **WHEN** a client streams UNSTABLE writes followed by COMMIT
- **THEN** writeback of earlier ranges starts before COMMIT, and COMMIT still fsyncs the whole file

### Requirement: Storage errors are mapped
WRITE, COPY and COMMIT SHALL answer NFS4ERR_NOSPC, NFS4ERR_DQUOT, NFS4ERR_FBIG or NFS4ERR_IO for ENOSPC, EDQUOT, EFBIG and EIO. A failed fsync SHALL be reported as an error, never as OK.

#### Scenario: Full disk
- **WHEN** a client writes to a full filesystem
- **THEN** WRITE answers NFS4ERR_NOSPC

### Requirement: Write verifier moves on failure
Any failed write, copy or sync, other than one failing with DELAY or STALE, SHALL change the write verifier's failure half and keep its boot half. Clients then resend UNSTABLE data instead of trusting a later COMMIT.

#### Scenario: Failed fsync
- **WHEN** a COMMIT's fsync fails and the client retries COMMIT
- **THEN** the verifier differs from the one returned by its earlier UNSTABLE WRITEs

### Requirement: OPEN create modes
OPEN SHALL create files under UNCHECKED4, GUARDED4, EXCLUSIVE4 and EXCLUSIVE4_1, and SHALL check the grace period before creating. For the exclusive modes, the 8-byte verifier SHALL be kept in the file's atime and mtime, so that a retry past the slot cache succeeds.

#### Scenario: O_EXCL create
- **WHEN** a 4.1 or 4.2 client creates a file with `O_EXCL`
- **THEN** OPEN EXCLUSIVE4_1 creates it

#### Scenario: Exclusive retry
- **WHEN** the same EXCLUSIVE4_1 OPEN is retried after its slot reply was lost
- **THEN** the retry succeeds on the file it already created

### Requirement: Client-supplied modes are not masked
barge SHALL run with umask 0, so a created object has exactly the mode the client sent.

#### Scenario: Mode 0644
- **WHEN** a client creates a file with mode 0644
- **THEN** the file on disk has mode 0644

### Requirement: CREATE makes directories and symlinks
CREATE SHALL make directories (NF4DIR) and symbolic links (NF4LNK). Any other type SHALL get NFS4ERR_BADTYPE.

#### Scenario: mkdir
- **WHEN** a client runs `mkdir`
- **THEN** the directory exists on the NAS with the requested mode
