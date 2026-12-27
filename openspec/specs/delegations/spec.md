# delegations Specification

## Purpose

Read delegations let clients cache files without asking again. They are recalled promptly whenever the file changes on the NAS or through another client, and revoked safely when a client does not answer.

## Requirements

### Requirement: Read delegations for read opens
barge SHALL grant read delegations only for opens without write access, and only to a client whose session has a back channel. A write open SHALL NOT receive a delegation. No delegation SHALL be granted, nor a reclaimed one (CLAIM_PREVIOUS) restored, while any open of the file, from any client, has write access, including the open an OPEN upgrades. Delegations SHALL be switchable off (`BARGE_DELEGATIONS=0` in `/etc/conf.d/barge`). Delegations exist only in Linux builds.

#### Scenario: Repeated open/read/close
- **WHEN** a client with a back channel opens a file read-only
- **THEN** OPEN returns a read delegation

#### Scenario: Write open
- **WHEN** a client opens a file for writing
- **THEN** OPEN returns no delegation

#### Scenario: Read open by an owner that writes the file
- **GIVEN** a Mac whose processes share one open owner, one of them with the file open for writing
- **WHEN** another of its processes opens the same file for reading, and barge upgrades the open
- **THEN** OPEN returns no delegation

#### Scenario: Another client writes the file
- **GIVEN** client A has the file open for writing
- **WHEN** client B opens it for reading
- **THEN** OPEN returns no delegation to B

#### Scenario: Reclaim beside a writer
- **GIVEN** a grace period after a restart, and client B has reopened the file for writing
- **WHEN** client A reclaims its read open with its delegation (CLAIM_PREVIOUS)
- **THEN** the reclaim succeeds without a delegation

#### Scenario: Delegations disabled
- **GIVEN** `BARGE_DELEGATIONS=0`
- **WHEN** any client opens a file
- **THEN** no delegation is granted

### Requirement: Local writes recall delegations
Each delegated file SHALL be guarded so that any open for writing on the NAS (shell, rsync, torrent client) triggers a CB_RECALL to the holder before the writer proceeds. The guard SHALL be lifted only while a change by the holder that writes or truncates the file runs, and once the holder writes during its own recall. A NAS writer that still has the file open when the holder's change ends SHALL trigger the recall then.

#### Scenario: NAS-side append
- **WHEN** a process on the NAS opens a delegated file for writing
- **THEN** barge sends CB_RECALL to the holder, and releases its kernel lease when the delegation is returned or revoked

#### Scenario: NAS writer during the holder's write
- **GIVEN** a process on the NAS opens the file for writing while the holder's WRITE runs
- **WHEN** the WRITE ends with that process still holding the file open
- **THEN** barge sends CB_RECALL to the holder

#### Scenario: NAS writer during the holder's rename
- **GIVEN** the holder's RENAME of the file runs
- **WHEN** a process on the NAS opens the file for writing
- **THEN** barge sends CB_RECALL to the holder before that process proceeds

### Requirement: Rename and unlink recall delegations
A NAS rename of or onto a delegated file, unlink or attribute change SHALL trigger recall on notification. A sweep SHALL check the kernel lease and inode every `min(10, max(1, lease/3))` seconds for missed changes. Neither SHALL recall during the holder's own change. Only attribute notifications and sweeps SHALL ignore an unchanged inode snapshot taken at grant or after the holder's last change.

#### Scenario: Write-then-rename
- **WHEN** rsync on the NAS renames a new file over a delegated file
- **THEN** barge recalls the delegation, and the client then reads the new file

#### Scenario: Lost notification
- **WHEN** the change notification for a delegated file is lost
- **THEN** the periodic sweep detects the change and recalls within the sweep interval

#### Scenario: NAS chmod during the holder's change
- **WHEN** a process on the NAS changes the file's mode while the holder's WRITE runs
- **THEN** barge does not recall the delegation for it

#### Scenario: What the record compares
- **WHEN** the file's change time, modification time, link count, mode, owner or group differs from the record
- **THEN** barge recalls the delegation

#### Scenario: NAS chmod right after the holder's change
- **WHEN** a process on the NAS changes the file's mode after the holder's SETATTR ended, within the same change-time tick
- **THEN** barge recalls the delegation, because the mode differs from the record
#### Scenario: Notification from before the grant
- **GIVEN** the file's mode was changed on the NAS just before a client opened it and got a delegation
- **WHEN** that change's notification arrives after the grant
- **THEN** barge does not recall the delegation

#### Scenario: Same-tick NAS rename
- **WHEN** a move notification arrives outside the holder’s change and the inode snapshot is unchanged
- **THEN** barge recalls the delegation

### Requirement: Watching costs scale with delegations, not directory size
Change detection SHALL watch delegated inodes, not directories, so that activity in a large directory wakes barge only for delegated files.

#### Scenario: Folder of 4,000 files
- **WHEN** one file of a 4,000-file folder is delegated and other files in the folder change
- **THEN** barge does no recall work for those changes

### Requirement: Callback security and versioning
CB_COMPOUND SHALL carry AUTH_SYS credentials and the session's own minor version.

#### Scenario: Linux 4.2 callback
- **WHEN** barge recalls a delegation from a Linux 4.2 client
- **THEN** the callback uses AUTH_SYS and minor version 2, and the client accepts it

### Requirement: Revocation after an unanswered lease
A recall not answered within one lease SHALL be revoked at the next sweep. Revocation SHALL release the local guard so that a blocked writer proceeds, and SHALL keep the delegation as revoked without blocking new grants.

#### Scenario: Holder never returns
- **WHEN** a client does not return a recalled delegation within one lease
- **THEN** the NAS-side writer proceeds and the delegation becomes revoked

### Requirement: Revoked delegations are reported
While a revoked delegation is kept, SEQUENCE SHALL set `SEQ4_STATUS_RECALLABLE_STATE_REVOKED` (`0x40`) for its client. The delegation stateid SHALL answer NFS4ERR_DELEG_REVOKED on TEST_STATEID, READ, READ_PLUS, SEEK, as a COPY/CLONE source, and on OPEN `CLAIM_DELEGATE_CUR` / `CLAIM_DELEG_CUR_FH`. FREE_STATEID or DELEGRETURN SHALL free it. Otherwise it SHALL be dropped after 10 leases.

#### Scenario: Client purges after revocation
- **WHEN** a client with a revoked delegation sends SEQUENCE, then TEST_STATEID, then FREE_STATEID
- **THEN** SEQUENCE carries `0x40`, TEST_STATEID reports DELEG_REVOKED, and after FREE_STATEID the flag clears

### Requirement: Stale-session recall rejections free immediately
A CB_RECALL rejected with BADHANDLE or BAD_STATEID after the granting OPEN's session slot has moved on SHALL be freed, not kept as revoked, when it is revoked a lease later. A BADHANDLE for an inode with no links left SHALL free the delegation it answers for at once, and no other.

#### Scenario: Client already forgot the delegation
- **WHEN** the client answers CB_RECALL with BAD_STATEID after a later request on the OPEN's slot
- **THEN** a lease later the delegation is freed rather than parked, and no `0x40` is announced for it

#### Scenario: Two recalls, one rejected
- **GIVEN** a client accepted the recall for a file that has been removed, and has not returned the delegation yet
- **WHEN** it answers the recall for another file with BADHANDLE
- **THEN** its DELEGRETURN for the first still succeeds

### Requirement: Revocation keeps courtesy state
Revoking a delegation SHALL NOT release the client's other courtesy state.

#### Scenario: Paused client
- **WHEN** a courtesy client's delegation is revoked
- **THEN** its opens and session remain and revive on its next SEQUENCE

### Requirement: Back channel follows the connection
When the back-channel connection closes, or a CB_RECALL write on it fails, barge SHALL mark the back channel down and send no further recalls on it. While it is down, SEQUENCE SHALL carry `SEQ4_STATUS_CB_PATH_DOWN` for a session that asked for a back channel at CREATE_SESSION, unless the client is a Mac.

#### Scenario: Connection reset
- **WHEN** a Linux client's TCP connection is killed and the client reconnects
- **THEN** its SEQUENCE replies carry CB_PATH_DOWN until it binds a back channel

### Requirement: Pending recalls resume after BIND_CONN_TO_SESSION
A recall waiting for a back channel SHALL be sent over the connection the client binds with BIND_CONN_TO_SESSION, starting 20 ms after the bind. It SHALL be sent in the same way over the back channel of a new session the client creates, also when the session it was first sent on is destroyed or replaced before the reply. A recall still unanswered one lease after it began SHALL be revoked.

#### Scenario: Recall after rebind
- **WHEN** a recall is pending and the client binds a new back channel
- **THEN** the recall is sent on it about 20 ms later, and the client returns the delegation

#### Scenario: New session instead of a rebind
- **WHEN** a recall is pending and the client creates a new session with a back channel
- **THEN** the recall is sent on that session

### Requirement: Callback DELAY is retried
A callback answered NFS4ERR_DELAY SHALL be retried after 100 ms, doubling up to 2 s. The retry SHALL reuse the CB_SEQUENCE sequence id when CB_SEQUENCE did not run or failed with an error other than RETRY_UNCACHED_REP or SEQ_FALSE_RETRY. A recall whose connection closed before its reply SHALL also reuse it.

#### Scenario: Client busy
- **WHEN** the client answers CB_SEQUENCE with NFS4ERR_DELAY
- **THEN** barge resends the callback with the same sequence id after 100 ms, then 200 ms, and so on up to 2 s

### Requirement: Macs never get back-channel status flags
A client whose EXCHANGE_ID implementation domain is `apple.com` SHALL never be sent `CB_PATH_DOWN` or `RECALLABLE_STATE_REVOKED` in SEQUENCE. Its revoked delegations SHALL be kept beyond 10 leases until DELEGRETURN, FREE_STATEID or client release.

#### Scenario: Mac loses its connection
- **WHEN** a Mac's back channel goes down and one of its delegations is recalled
- **THEN** the recall is revoked at once, SEQUENCE carries neither CB_PATH_DOWN nor `0x40`, and its stateid answers DELEG_REVOKED until DELEGRETURN

### Requirement: Single back channel per session
The back channel SHALL be the connection most recently bound for it. When that connection closes, barge SHALL NOT fall back to an older connection.

#### Scenario: nconnect
- **WHEN** a Linux client mounts with `nconnect` and offers only its first connection for callbacks
- **THEN** recalls go over that connection

### Requirement: The holder's own changes keep its delegation
A change to a delegated file that the client holding the delegation makes through barge SHALL NOT recall that delegation. The changes covered are WRITE, COPY or CLONE into the file, ALLOCATE, DEALLOCATE, SETATTR, an OPEN that truncates it, RENAME or LINK of it, and a REMOVE that leaves it a name. A REMOVE, or a RENAME over it, that takes its last name SHALL recall the delegation. Linux builds only.

#### Scenario: Holder writes its delegated file
- **GIVEN** a Mac holds a read delegation on `._have` and opens it again for writing
- **WHEN** it sends WRITE, then SETATTR of mtime, on the file
- **THEN** both succeed, no CB_RECALL is sent, and the delegation stays held

#### Scenario: Holder renames its delegated file
- **WHEN** the holder renames the file it holds a delegation on
- **THEN** no CB_RECALL is sent for the rename's change notification

#### Scenario: Holder removes its delegated file
- **WHEN** the holder removes the only name of the file it holds a delegation on, or renames another file over it
- **THEN** barge sends CB_RECALL for it, so that the client returns it and the file's space is freed

#### Scenario: Another client writes during the holder's write
- **GIVEN** the holder's WRITE to the file is running
- **WHEN** another client sends WRITE to the same file
- **THEN** that WRITE gets NFS4ERR_DELAY and barge recalls the holder's delegation

### Requirement: The holder's named-attribute changes keep its delegation
A change to the named attributes of a delegated file that the holder makes through barge SHALL NOT recall that delegation: creating or truncating one of its named attributes with OPEN, a named-attribute WRITE, SETATTR of a named attribute's size, and REMOVE or RENAME of a named attribute. Another client's such change during the holder's change SHALL be answered NFS4ERR_DELAY and SHALL recall it. Linux builds only.

#### Scenario: Holder writes an extended attribute on a namedattr mount
- **GIVEN** a Mac mounted with `namedattr` holds a read delegation on `have`
- **WHEN** it runs `xattr -w` on `have`, which sends OPEN of a named attribute with create, then WRITE to it
- **THEN** no CB_RECALL is sent and the delegation stays held

### Requirement: Another client's change recalls first
A change through barge to a delegated file, by a client that does not hold the delegation, SHALL be answered NFS4ERR_DELAY and SHALL recall the delegation, also when the change breaks no lease (RENAME, LINK, REMOVE, SETATTR of mode or times, a named-attribute change). OPEN SHALL grant no delegation while any client's change to the file runs, nor for a while after a recall for another's change or OPEN. Linux builds only.

#### Scenario: Another client renames the file
- **GIVEN** client A holds a read delegation on a file and is not changing it
- **WHEN** client B renames the file
- **THEN** B's RENAME gets NFS4ERR_DELAY, barge recalls A's delegation, and B's retry succeeds once A has returned it

#### Scenario: Two holders
- **GIVEN** clients A and C each hold a read delegation on a file
- **WHEN** A opens it for writing
- **THEN** the OPEN gets NFS4ERR_DELAY and barge recalls C's delegation; once C has returned it, A's retry succeeds and A keeps its delegation

#### Scenario: Read open during a write-back
- **GIVEN** a client's WRITE with the bypass stateid to a file is running
- **WHEN** a client opens the file for reading
- **THEN** OPEN returns no delegation

#### Scenario: A reader that keeps reopening
- **GIVEN** client A opens, reads and closes a file over and over, and holds a delegation on it
- **WHEN** client B removes the file, and A returns the recalled delegation and opens the file again
- **THEN** A's new OPEN gets no delegation, and B's retried REMOVE succeeds

### Requirement: Only real changes recall
COMMIT SHALL recall nothing. Before recall, REMOVE, RENAME and LINK SHALL return NOTDIR for a non-directory or ACCESS if mode bits deny the squashed client. RENAME of a missing name SHALL return NOENT before recall. The kernel decides unsquashed access, sticky-bit and ACL checks. These access checks apply on both builds. Only Linux grants delegations.

#### Scenario: Another client's COMMIT
- **WHEN** client B sends COMMIT for a file client A holds a delegation on
- **THEN** the COMMIT succeeds and A's delegation stays held

#### Scenario: REMOVE the directory refuses
- **GIVEN** client A holds a delegation on a file in a directory whose mode lets client B only read and search it
- **WHEN** B removes the file
- **THEN** B gets NFS4ERR_ACCESS and A's delegation stays held

#### Scenario: RENAME of nothing
- **GIVEN** client A holds a delegation on `f`
- **WHEN** client B renames `missing` to `f`
- **THEN** B gets NFS4ERR_NOENT and A's delegation stays held

#### Scenario: Unsquashed root
- **WHEN** the kernel allows root to remove a name in a directory without search bits
- **THEN** the unsquashed operation can succeed

### Requirement: The holder writes back during its recall
While a delegation is being recalled, its holder's WRITE and other changes to the file SHALL go ahead rather than get NFS4ERR_DELAY, so that the holder can flush its cached data and return the delegation. From the holder's first such write to the return, a process on the NAS that opens the file for writing SHALL no longer be held up. Linux builds only.

#### Scenario: Holder flushes during the recall
- **GIVEN** client A's delegation on a file is being recalled because client B renamed it
- **WHEN** A sends WRITE to the file before DELEGRETURN
- **THEN** the WRITE succeeds

### Requirement: A callback holds up nobody
Sending a callback SHALL NOT delay any request of another client, however long the callback's receiver leaves its connection unread. A callback not answered within one lease SHALL be given up: later recalls to that client SHALL be sent, and a reply that still comes SHALL be ignored. Linux builds only.

#### Scenario: Holder stops reading
- **GIVEN** client A holds a delegation and reads nothing from its connection, whose buffers are full
- **WHEN** a process on the NAS opens the file for writing
- **THEN** client B's requests are answered as before, and the process goes on when A's delegation is revoked

#### Scenario: Recall after an unanswered one
- **GIVEN** a client that did not answer a CB_RECALL for a lease, and holds a delegation on another file
- **WHEN** that other file is opened for writing on the NAS
- **THEN** the client is sent a CB_RECALL for it

### Requirement: Another client's OPEN recalls first
An OPEN for writing, or with deny READ, of a file another client holds a delegation on SHALL be answered NFS4ERR_DELAY and SHALL recall the delegation (RFC 8881 §10.4). The holder's own OPEN SHALL NOT recall its delegation, and a reclaim (CLAIM_PREVIOUS) SHALL recall none. Linux builds only.

#### Scenario: Another client opens the file for writing
- **GIVEN** client A holds a read delegation on a file
- **WHEN** client B opens the file for writing, or for reading with deny READ
- **THEN** B's OPEN gets NFS4ERR_DELAY, barge recalls A's delegation, and B's retry succeeds once A has returned it and has no open that conflicts

### Requirement: Every name of a file counts
A delegation, a share reservation, a lock and a change SHALL concern the file, through any of its names and any export of its filesystem.

#### Scenario: Hard link in a nested export
- **GIVEN** `/share` and `/share/sub` are exports of one filesystem, and `sub/link` is a hard link to `file`
- **WHEN** client A holds a delegation on `file` and client B changes the mode of `sub/link`
- **THEN** B gets NFS4ERR_DELAY and barge recalls A's delegation
