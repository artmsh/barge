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
Any failed write, copy or sync, other than one failing with DELAY or STALE, or refused before it reached the file, SHALL change the write verifier's failure half and keep its boot half. Clients then resend UNSTABLE data instead of trusting a later COMMIT.

#### Scenario: Failed fsync
- **WHEN** a COMMIT's fsync fails and the client retries COMMIT
- **THEN** the verifier differs from the one returned by its earlier UNSTABLE WRITEs

### Requirement: OPEN create modes
OPEN SHALL create files under UNCHECKED4, GUARDED4, EXCLUSIVE4 and EXCLUSIVE4_1, and SHALL check the grace period before creating. For the exclusive modes, the 8-byte verifier SHALL be kept in the file's atime and mtime, so that a retry past the slot cache succeeds. On a Linux filesystem that has unnamed temporary files, the file SHALL get its name only once the verifier is stored.

#### Scenario: O_EXCL create
- **WHEN** a 4.1 or 4.2 client creates a file with `O_EXCL`
- **THEN** OPEN EXCLUSIVE4_1 creates it

#### Scenario: Exclusive retry
- **WHEN** the same EXCLUSIVE4_1 OPEN is retried after its slot reply was lost
- **THEN** the retry succeeds on the file it already created

#### Scenario: Killed during an exclusive create
- **WHEN** barge is killed on ext4 while it stores the verifier, and the client repeats the OPEN after the restart
- **THEN** the OPEN creates the file

### Requirement: Client-supplied modes are not masked
barge SHALL run with umask 0, so a created object has exactly the mode the client sent. When the kernel withholds a new directory's set-uid, set-gid or sticky bit from the squashed identity, the reply's attrset SHALL leave `mode` out.

#### Scenario: Mode 0644
- **WHEN** a client creates a file with mode 0644
- **THEN** the file on disk has mode 0644

#### Scenario: Sticky directory
- **WHEN** a client creates a directory with mode 01777
- **THEN** the directory has that mode, or the reply's attrset does not name `mode`

### Requirement: CREATE makes directories and symlinks
CREATE SHALL make directories (NF4DIR) and symbolic links (NF4LNK). Any other type SHALL get NFS4ERR_BADTYPE.

#### Scenario: mkdir
- **WHEN** a client runs `mkdir`
- **THEN** the directory exists on the NAS with the requested mode

### Requirement: Largest offset
A WRITE or COPY that would end past offset 2^63 - 1 SHALL answer NFS4ERR_FBIG and SHALL write nothing.

#### Scenario: WRITE at 2^64 - 1
- **WHEN** a client WRITEs five bytes at offset 2^63 - 1, 2^63 or 2^64 - 1
- **THEN** barge answers NFS4ERR_FBIG, and the file and the write verifier are unchanged

### Requirement: A refused OPEN changes nothing
An OPEN of an existing file with size 0 SHALL truncate it only when the OPEN succeeds. One that is answered with an error, NFS4ERR_DELAY included, SHALL leave the file's data and the owner's open as they were. The same holds for a named attribute.

#### Scenario: Truncating OPEN against a deny reservation
- **GIVEN** client A has a file open with deny WRITE
- **WHEN** client B opens it for writing with size 0
- **THEN** B gets NFS4ERR_SHARE_DENIED and the file keeps its data

### Requirement: Named-attribute writes are serialized
Concurrent writes to the same named attribute SHALL serialize their read-modify-write sequence so bytes from neither write are lost.

#### Scenario: Concurrent named-attribute writes
- **WHEN** two clients write disjoint ranges of one named attribute concurrently
- **THEN** both ranges are present in the final value
