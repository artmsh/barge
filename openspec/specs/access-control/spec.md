# access-control Specification

## Purpose

Which hosts may reach which shares, and under which identity they act. Clients that skip ACCESS or present special stateids stay within what the mode bits allow.

## Requirements

### Requirement: Per-export squash
In exports-table mode, each host rule SHALL choose `all_squash`, with `anonuid`/`anongid` defaulting to 65534:65534, or `no_all_squash`, which uses barge's own ids and is the default. In single-tree mode, `BARGE_SQUASH=uid:gid` SHALL apply `all_squash` to every client.

#### Scenario: Different squash per share
- **GIVEN** `backups` squashes to 1001 and `private` to 1002
- **WHEN** the same client creates a file in each
- **THEN** the files are owned by 1001 and 1002

### Requirement: Operations run as the squashed identity
Mutating operations and permission checks SHALL run with the matched export and host's ids, so that kernel permission checks follow that identity. RPC credentials SHALL NOT be used. On Linux, WRITE, COPY, CLONE, ALLOCATE and DEALLOCATE on a file with a set-uid or set-gid bit SHALL clear the bits that a write by that identity on the NAS clears.

#### Scenario: Squashed write
- **GIVEN** squash 501:1000
- **WHEN** a client opens for write a file writable only by uid 0
- **THEN** OPEN answers NFS4ERR_ACCESS

#### Scenario: Write to a set-uid program
- **GIVEN** squash 501:1000 and a program of another user, group 1000, mode 06775
- **WHEN** a client writes one byte to it
- **THEN** its mode on the NAS is 0775

### Requirement: chmod and utimes widened for writers
When the kernel refuses chmod or utimes for want of ownership, barge SHALL retry it with its own ids, but only if the squashed identity may write the file. chown SHALL never be retried this way.

#### Scenario: dot_clean on another uid's file
- **WHEN** a squashed client sets the mtime of a group-writable file owned by another uid
- **THEN** the SETATTR succeeds

#### Scenario: chown stays refused
- **WHEN** a squashed client changes the owner of another uid's file
- **THEN** SETATTR answers NFS4ERR_PERM

### Requirement: Requested owners become squashed ids
On a squashed export, an `owner` or `owner_group` the client asks for, numeric or `user@domain`, SHALL be replaced by the squashed ids. Asking for ids the file already has, before or after that replacement, SHALL change nothing and need no right.

#### Scenario: Mac mv across filesystems
- **WHEN** a Mac sets owner 501 and group 20 on a file it copied in
- **THEN** SETATTR succeeds and the file keeps the squashed owner and group

#### Scenario: The owner a file has
- **GIVEN** squash 501:1000 and a file of uid 1002
- **WHEN** a client sets its owner to 1002
- **THEN** SETATTR succeeds and the owner stays 1002

### Requirement: Host allowlist at accept
In single-tree mode, `BARGE_CLIENTS` (comma-separated IPv4 addresses or CIDRs) SHALL limit which hosts may connect. Unset or `0` SHALL admit every host. In exports-table mode, the union of all export hosts SHALL gate TCP accept, and any `*` rule SHALL admit every peer.

#### Scenario: Unlisted host
- **GIVEN** `BARGE_CLIENTS=192.168.88.10`
- **WHEN** 192.168.88.50 connects
- **THEN** the connection is closed at accept

### Requirement: Per-export host rules
An export's host rules SHALL accept IPv4 addresses, CIDRs and `*`, and the narrowest matching rule SHALL apply. A host with no matching rule SHALL get NFS4ERR_ACCESS on PUTFH and LOOKUP into that export.

#### Scenario: Narrowest match
- **GIVEN** an export with `192.168.88.0/24(ro)` and `192.168.88.10(rw)`
- **WHEN** 192.168.88.10 writes
- **THEN** the `rw` rule applies

#### Scenario: Unlisted host on a restricted export
- **WHEN** a host outside an export's rules sends PUTFH with that export's handle
- **THEN** barge answers NFS4ERR_ACCESS

### Requirement: Mode checked on every read path
Using the matched identity's class of the mode bits:
- LOOKUP and LOOKUPP SHALL need search permission on the directory;
- READDIR SHALL need read permission on the directory;
- named attributes SHALL be as readable as their file;
- READ, READ_PLUS, SEEK and the COPY/CLONE source SHALL need read permission on the file;
- ALLOCATE, DEALLOCATE and the CLONE target SHALL need write permission.

These checks SHALL apply whatever the stateid. GETATTR SHALL need no permission.

#### Scenario: Another user's private file
- **GIVEN** squash 501:1000
- **WHEN** a client READs another user's mode-0600 file with any stateid
- **THEN** barge answers NFS4ERR_ACCESS

#### Scenario: Private directory
- **WHEN** the squashed identity does READDIR on another user's mode-0700 directory
- **THEN** barge answers NFS4ERR_ACCESS

### Requirement: Owner override on data operations
On a squashed export, the data checks (READ, READ_PLUS, SEEK, the COPY/CLONE source, ALLOCATE, DEALLOCATE, the CLONE target, and WRITE with the anonymous or bypass stateid) SHALL pass for the file's owner whatever the mode, and for anyone else execute permission SHALL count as read. Directory and named-attribute checks and OPEN SHALL get no override. WRITE with an open's or a lock's stateid SHALL rely on that open's write access and SHALL do no mode check.

#### Scenario: Mode 0 after open
- **WHEN** the owner chmods an open file to 0 and keeps reading and writing it
- **THEN** READ and WRITE succeed

#### Scenario: Special-stateid WRITE to a file the client may only read
- **GIVEN** a squashed export whose client identity has only read permission on a file
- **WHEN** the client sends WRITE to it with the bypass stateid
- **THEN** barge answers NFS4ERR_ACCESS and the file is unchanged

### Requirement: Special stateids
READ, READ_PLUS, SEEK, WRITE, SETATTR of size, ALLOCATE, DEALLOCATE and both sides of COPY and CLONE SHALL accept the anonymous and the bypass stateid (RFC 8881 §8.2.3), with the file's mode deciding. A conflicting deny open SHALL refuse them (NFS4ERR_SHARE_DENIED), as SHALL a grace period with `barge.deny` present (NFS4ERR_GRACE); a read with the bypass one passes both. A write with any other stateid that is no open's or lock's SHALL get NFS4ERR_BAD_STATEID.

#### Scenario: Anonymous read against deny-read
- **WHEN** a file is open with deny READ and another client READs it with the anonymous stateid
- **THEN** barge answers NFS4ERR_SHARE_DENIED

#### Scenario: Bypass stateid
- **WHEN** the same READ uses the all-ones bypass stateid
- **THEN** it succeeds

#### Scenario: macOS writes back after its last CLOSE
- **GIVEN** a Mac opened a file, wrote it and closed it, and still holds cached data for it
- **WHEN** it sends that data as WRITE with the bypass stateid
- **THEN** the WRITE succeeds and the Mac starts no state recovery

#### Scenario: Special-stateid WRITE against deny-write
- **WHEN** another owner holds the file open with deny WRITE and a client WRITEs it, or sets its size, with the anonymous or the bypass stateid
- **THEN** barge answers NFS4ERR_SHARE_DENIED and the file is unchanged

#### Scenario: Special-stateid WRITE in grace
- **WHEN** a grace period started with `barge.deny` present runs and a client WRITEs with the bypass stateid
- **THEN** barge answers NFS4ERR_GRACE

#### Scenario: Named attribute the mode keeps read-only
- **GIVEN** a share squashed to an id whose mode bits on a file allow reading only
- **WHEN** a client WRITEs one of the file's named attributes with the anonymous or the bypass stateid
- **THEN** barge answers NFS4ERR_ACCESS

#### Scenario: A closed open's stateid
- **WHEN** a client WRITEs with the stateid of an open it has closed
- **THEN** barge answers NFS4ERR_BAD_STATEID

#### Scenario: COPY into a file that was not opened
- **WHEN** a client COPYs into a file its mode lets it write, with the anonymous stateid for the destination
- **THEN** the copy is made

### Requirement: Root without a squash
Where no squash applies and barge runs as root, the mode checks on its operations SHALL let it pass whatever the mode, as root passes them on the NAS. ACCESS SHALL grant execute on a file only if its mode has an execute bit.

#### Scenario: Directory without mode bits
- **GIVEN** a rule with `no_all_squash`
- **WHEN** a client lists a directory of mode 0000 and looks up a name in it
- **THEN** both succeed
