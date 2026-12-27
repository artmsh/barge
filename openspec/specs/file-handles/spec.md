# file-handles Specification

## Purpose

File handles that identify an inode rather than a path, cannot be forged or re-targeted, and stay valid across renames and restarts.

## Requirements

### Requirement: Handles identify inodes, not paths
A file handle SHALL carry, in order: a type byte; the 1-byte number of its export (`0xff` for the pseudo-root); the kernel's own handle for the inode on Linux (the inode number on macOS, a synthetic node id for pseudo-root objects); and an 8-byte SipHash-2-4 tag keyed by the server key.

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
A handle whose tag does not verify, whose export byte was altered, or whose export's path is no longer in the exports table SHALL be answered NFS4ERR_STALE.

#### Scenario: Forged handle
- **WHEN** a client sends PUTFH with a handle whose tag was not made with the server key
- **THEN** barge answers NFS4ERR_STALE

#### Scenario: Re-targeted export byte
- **WHEN** a client changes a valid handle's export number
- **THEN** barge answers NFS4ERR_STALE

### Requirement: Handles survive restarts
Handles SHALL stay valid across server restarts as long as the server's state directory is kept (`barge.key` and `barge.numbers`) and their export's path is in the exports table, whatever the table's order. In both single-tree and table mode, barge SHALL keep the number of each export path in `barge.numbers`, first written in the table's order, SHALL give a new path a number no path had before, and SHALL refuse to start when it cannot read the file or has used all 255 numbers.

#### Scenario: New binary
- **WHEN** barge restarts with the same `barge.key`
- **THEN** handles issued before the restart are still accepted

#### Scenario: Upgrade from a barge without barge.numbers
- **GIVEN** a state directory with `barge.key` and no `barge.numbers`
- **WHEN** barge starts with the exports table its predecessor had
- **THEN** handles issued by the predecessor are still accepted

#### Scenario: Reordered exports table
- **WHEN** barge restarts with the lines of its exports table in another order
- **THEN** a handle still belongs to its own export and that export's rules, and each export keeps its `fsid`

#### Scenario: Removed export
- **WHEN** barge restarts without an export's line and with a new path in the table
- **THEN** the removed export's handles are answered NFS4ERR_STALE, and accepted again once the line is back

#### Scenario: Switch export modes
- **WHEN** a single-tree export is replaced by a table containing only a different path
- **THEN** its old handles are stale and become valid again when the original export returns

### Requirement: Handles stay inside their export
An object on a filesystem or bind mount below an export that is not itself an export SHALL get no handle, and a handle SHALL NOT resolve to a directory outside its export: such a handle SHALL be answered NFS4ERR_STALE.

#### Scenario: Directory moved out of the export
- **GIVEN** a client holds a handle of a directory in an export
- **WHEN** the directory is moved out of the export on the NAS and the client uses the handle
- **THEN** barge answers NFS4ERR_STALE

#### Scenario: Export directory renamed
- **WHEN** the export's own directory is renamed on the NAS while a Linux build of barge serves it
- **THEN** handles of the directories in it are still accepted

### Requirement: Handle resolution errors
barge SHALL distinguish permission failures from a missing inode and SHALL validate the inode opened by path on macOS against the handle.

#### Scenario: Unreadable directory
- **WHEN** macOS denies access to the directory named by PUTFH
- **THEN** barge answers ACCESS

#### Scenario: Replaced inode
- **WHEN** a replacement rename makes an unheld handle resolve to a different inode
- **THEN** a metadata read answers STALE
