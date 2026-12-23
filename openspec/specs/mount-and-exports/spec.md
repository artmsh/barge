# mount-and-exports Specification

## Purpose

How clients reach barge and what they see when they mount it: protocol versions, the single TCP port, client identity limits, and the two export modes, single-tree and exports-table with an NFSv4 pseudo-root.

## Requirements

### Requirement: NFSv4.1 and NFSv4.2 over one TCP port
barge SHALL serve RPC program 100003 version 4 with minor versions 1 and 2 over a single TCP port, with no rpcbind or mountd. The port SHALL be barge's first argument and SHALL default to 20490. The OpenRC service SHALL set it from `BARGE_PORT`, default 2049.

#### Scenario: Linux mounts at 4.2
- **WHEN** a Linux client mounts `HOST:/<share>` with `vers=4.2` on barge's port
- **THEN** the mount succeeds and the session uses minor version 2

#### Scenario: Mac mounts at 4.1
- **WHEN** a macOS client mounts with `mount_nfs -o vers=4.1`
- **THEN** the mount succeeds and the session uses minor version 1

#### Scenario: Default port
- **WHEN** the barge binary starts with no port argument
- **THEN** it listens on TCP port 20490

### Requirement: NFSv4.0 is refused
barge SHALL answer a COMPOUND with minor version 0 with NFS4ERR_MINOR_VERS_MISMATCH.

#### Scenario: 4.0 client
- **WHEN** a client sends a COMPOUND with minorversion 0
- **THEN** barge answers NFS4ERR_MINOR_VERS_MISMATCH

### Requirement: Client owners up to 1024 bytes
EXCHANGE_ID SHALL accept a client owner of up to 1024 bytes.

#### Scenario: macOS owner
- **WHEN** macOS 27 sends EXCHANGE_ID with a 151-byte owner
- **THEN** barge returns a client id and the mount proceeds

### Requirement: Single-tree export mode
When no exports table is configured, barge SHALL export one directory (`BARGE_DIR`), and clients SHALL mount its subdirectories as `HOST:/<share>`.

#### Scenario: Share below the tree
- **GIVEN** `BARGE_DIR=/mnt/HD/HD_a2` and no exports table
- **WHEN** a client mounts `HOST:/Media`
- **THEN** it sees the contents of `/mnt/HD/HD_a2/Media`

### Requirement: Exports-table mode
barge SHALL read an exports table in `/etc/exports` syntax from the file named by `BARGE_EXPORTS`. If that is unset or empty, it SHALL read `/etc/barge.exports` when that file exists. `BARGE_EXPORTS=0` SHALL force single-tree mode, and a named file that is missing SHALL stop startup. Export paths are absolute host paths. When all of them lie under `BARGE_DIR`, clients SHALL see them relative to it; otherwise they SHALL see the full path.

#### Scenario: Default table file
- **GIVEN** `BARGE_EXPORTS` is unset and `/etc/barge.exports` exists
- **WHEN** barge starts
- **THEN** it serves the exports listed in `/etc/barge.exports`

#### Scenario: Forced single-tree
- **GIVEN** `BARGE_EXPORTS=0`
- **WHEN** barge starts
- **THEN** it serves single-tree mode even if `/etc/barge.exports` exists

### Requirement: Pseudo-root browsing
In exports-table mode, barge SHALL present an NFSv4 pseudo-root `/` that joins exports through intermediate pseudo-directories. On pseudo-root handles it SHALL answer PUTROOTFH, LOOKUP, LOOKUPP, READDIR, GETATTR, ACCESS, SECINFO and SECINFO_NO_NAME.

#### Scenario: Intermediate directory
- **GIVEN** only `/Media/icloud` is exported
- **WHEN** a permitted client does READDIR on `/`
- **THEN** it sees `Media` as a pseudo-directory, and LOOKUP of `Media/icloud` reaches the export

### Requirement: Nested exports
An export nested inside another export SHALL be served as its own export, with its own rules, at the nested path.

#### Scenario: Sub-export crossing
- **GIVEN** `/Media` and `/Media/icloud` are both exported with different rules
- **WHEN** a client looks up `icloud` from `/Media`
- **THEN** the result is the root of the `/Media/icloud` export, governed by that export's rules

### Requirement: Per-export filesystem identity
Each export SHALL report its own `fsid`, and the pseudo-root SHALL report fsid 0. In a READDIR of its parent, an export root's entry SHALL report a `mounted_on_fileid` distinct from the root's own `fileid`, so that clients detect the filesystem boundary.

#### Scenario: Crossing into an export
- **WHEN** a client does GETATTR on two different exports' roots
- **THEN** their `fsid` values differ

### Requirement: Host-specific visibility of the pseudo-root
Unless `/` itself is exported to it, a host SHALL see in the pseudo-root only the exports, and the pseudo-directories leading to them, that its host rules permit. An export that does not admit the host but contains one that does SHALL appear to it as a pseudo-directory showing only the way there, also inside an export that admits it, and LOOKUPP from it SHALL lead back to the directory of that export it is in.

#### Scenario: Unpermitted share hidden
- **GIVEN** export `/private` admits only 192.168.88.10
- **WHEN** host 192.168.88.30 lists `/`
- **THEN** `private` is absent from the READDIR reply

#### Scenario: Open export inside a closed one
- **GIVEN** `/Media` admits only 192.168.88.10, and `/Media/icloud` admits 192.168.88.30
- **WHEN** 192.168.88.30 lists `/Media`
- **THEN** it sees `icloud` alone, can enter it, and gets NFS4ERR_NOENT for every other name in `/Media`

### Requirement: Filesystems mounted below an export
A filesystem or bind mount below an export that the exports table does not name SHALL NOT be served: LOOKUP, OPEN, REMOVE and RENAME of its mount point SHALL answer NFS4ERR_ACCESS without changing anything in it, and READDIR SHALL treat its entry as one whose attributes cannot be read. An export that is a mount point SHALL be reached as any nested export is.

#### Scenario: Disk mounted in a share
- **GIVEN** an ext4 disk mounted at `usb` inside the export `/Media`
- **WHEN** a client looks up `usb` in `/Media`
- **THEN** barge answers NFS4ERR_ACCESS

#### Scenario: The disk exported as well
- **GIVEN** `/Media` and `/Media/usb` are both exported
- **WHEN** a client looks up `usb` in `/Media`
- **THEN** it reaches the disk's own root directory
