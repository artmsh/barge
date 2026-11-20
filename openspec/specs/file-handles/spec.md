# file-handles Specification

## Purpose

File handles that identify an inode rather than a path, cannot be forged or re-targeted, and stay valid across renames and restarts.

## Requirements

### Requirement: Handles identify inodes, not paths
A file handle SHALL carry, in order: a type byte; a 1-byte export index (`0xff` for the pseudo-root); the kernel's own handle for the inode on Linux (the inode number on macOS, a synthetic node id for pseudo-root objects); and an 8-byte SipHash-2-4 tag keyed by the server key.

#### Scenario: Folder renamed above an open file
- **WHEN** a client holds a file open and a folder above it is renamed
- **THEN** the client's handle still resolves to the same file

### Requirement: Hard links share one identity
Two names for one inode SHALL resolve to the same handle and the same `fileid`.

#### Scenario: Hard link
- **WHEN** a client looks up two hard links to one file
- **THEN** both return the same handle and fileid, and delegations or opens on one apply to the other

### Requirement: fileid is the inode number
`fileid` SHALL be the file's `st_ino`, so that `du`, `cp -a` and `rsync -H` detect hard links.

#### Scenario: Two links, one fileid
- **WHEN** a client does GETATTR `fileid` on two hard links to one file
- **THEN** both report that file's `st_ino`

### Requirement: Unverifiable handles are stale
A handle whose tag does not verify, whose export byte was altered, or whose export index no longer exists SHALL be answered NFS4ERR_STALE.

#### Scenario: Forged handle
- **WHEN** a client sends PUTFH with a handle whose tag was not made with the server key
- **THEN** barge answers NFS4ERR_STALE

#### Scenario: Re-targeted export byte
- **WHEN** a client changes a valid handle's export index byte
- **THEN** barge answers NFS4ERR_STALE

### Requirement: Handles survive restarts
Handles SHALL stay valid across server restarts as long as the server key file (`barge.key`) is kept and the order of exports in the exports table is unchanged.

#### Scenario: New binary
- **WHEN** barge restarts with the same `barge.key`
- **THEN** handles issued before the restart are still accepted
