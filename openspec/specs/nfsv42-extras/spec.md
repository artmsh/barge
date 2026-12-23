# nfsv42-extras Specification

## Purpose

NFSv4.2 operations that let clients copy on the server, find holes, preallocate and punch holes, and read sparse files, without moving bytes over the network or paying a refused round trip.

## Requirements

### Requirement: Server-side COPY
COPY (RFC 7862 §15.2) within one server SHALL copy with `copy_file_range`, falling back to read/write on EXDEV or EOPNOTSUPP, and SHALL copy at most 4 MiB per operation, reporting the short count. It SHALL reply UNSTABLE4, leaving durability to the client's COMMIT. The source SHALL need an export rule that admits the client plus read permission by mode. The destination SHALL need an `rw` rule.

#### Scenario: cp of a 128 MiB file
- **WHEN** GNU `cp` on a Linux 4.2 mount copies a 128 MiB file within the NAS
- **THEN** each COPY copies at most 4 MiB, the client re-issues COPY for the remainder, and no file data crosses the network

#### Scenario: Destination read-only
- **WHEN** the destination export's rule is `ro`
- **THEN** COPY answers NFS4ERR_ROFS

### Requirement: SEEK
SEEK SHALL answer with `SEEK_DATA` / `SEEK_HOLE` from the filesystem.

#### Scenario: Sparse file
- **WHEN** a client seeks for data from offset 0 in a file that begins with a hole
- **THEN** SEEK returns the first data offset

### Requirement: ALLOCATE and DEALLOCATE
ALLOCATE SHALL preallocate with `fallocate`, and DEALLOCATE SHALL punch holes.

#### Scenario: fallocate --punch-hole
- **WHEN** a Linux client punches a hole in a file
- **THEN** the range reads back as zeros and its blocks are freed

### Requirement: READ_PLUS
READ_PLUS SHALL return one DATA or HOLE segment per reply.

#### Scenario: Read inside a hole
- **WHEN** a client sends READ_PLUS at an offset inside a hole
- **THEN** the reply carries one HOLE segment

### Requirement: CLONE where reflink exists
CLONE SHALL use the filesystem's reflink. Where the filesystem has none, CLONE SHALL answer NFS4ERR_NOTSUPP. Across filesystems, it SHALL answer NFS4ERR_XDEV.

#### Scenario: ext4 export
- **WHEN** a client sends CLONE on an ext4 export
- **THEN** barge answers NFS4ERR_NOTSUPP

### Requirement: What COPY takes
Source and destination of COPY SHALL be regular files: a named attribute, a FIFO, a socket or a device SHALL answer NFS4ERR_WRONG_TYPE. A source offset, or offset plus count, past the end of the source SHALL answer NFS4ERR_INVAL; a count of 0 is all from the offset to the end. An old or future seqid in either stateid SHALL answer as it does for READ and WRITE.

#### Scenario: Range past the end
- **WHEN** a client copies 11 bytes from 10 bytes before the end of the source
- **THEN** COPY answers NFS4ERR_INVAL and the destination is unchanged

#### Scenario: Named attribute
- **WHEN** a client COPYs to or from a named attribute
- **THEN** COPY answers NFS4ERR_WRONG_TYPE, and the attribute and its file are unchanged
