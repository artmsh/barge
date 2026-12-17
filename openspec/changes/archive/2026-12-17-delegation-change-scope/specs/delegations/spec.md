## MODIFIED Requirements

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
A rename onto, a rename of, an unlink of, or an attribute change to a delegated file on the NAS SHALL trigger a recall as soon as the inode's change notification arrives. A periodic sweep SHALL catch lost notifications by checking the kernel lease and the inode, every `min(10, max(1, lease/3))` seconds. A notification or sweep SHALL NOT recall while the holder's own change runs, nor when it finds the inode as barge recorded it at the grant or after the holder's last change.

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

### Requirement: Another client's change recalls first
A change through barge to a delegated file, by a client that does not hold the delegation, SHALL be answered NFS4ERR_DELAY and SHALL recall the delegation, also when the change breaks no lease (RENAME, LINK, REMOVE, SETATTR of mode or times, a named-attribute change). OPEN SHALL grant no delegation while any client's change to the file runs, nor for a while after a recall for another's change. Linux builds only.

#### Scenario: Another client renames the file
- **GIVEN** client A holds a read delegation on a file and is not changing it
- **WHEN** client B renames the file
- **THEN** B's RENAME gets NFS4ERR_DELAY, barge recalls A's delegation, and B's retry succeeds once A has returned it

#### Scenario: Two holders
- **GIVEN** clients A and C each hold a read delegation on a file, and A has it open for writing
- **WHEN** A sends WRITE
- **THEN** the WRITE gets NFS4ERR_DELAY and barge recalls C's delegation; once C has returned it, A's retry succeeds and A keeps its delegation

#### Scenario: Read open during a write-back
- **GIVEN** a client's WRITE with the bypass stateid to a file is running
- **WHEN** a client opens the file for reading
- **THEN** OPEN returns no delegation

#### Scenario: A reader that keeps reopening
- **GIVEN** client A opens, reads and closes a file over and over, and holds a delegation on it
- **WHEN** client B removes the file, and A returns the recalled delegation and opens the file again
- **THEN** A's new OPEN gets no delegation, and B's retried REMOVE succeeds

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

## ADDED Requirements

### Requirement: Only real changes recall
COMMIT SHALL recall no delegation: it changes no data. A REMOVE, RENAME or LINK that the directory's mode bits refuse the client SHALL get NFS4ERR_ACCESS, and one whose directory handle is no directory NFS4ERR_NOTDIR, before any recall; the sticky bit and ACLs are left to the kernel, after the recall. The NFS4ERR_ACCESS answer applies to both builds; delegations exist in Linux builds only.

#### Scenario: Another client's COMMIT
- **WHEN** client B sends COMMIT for a file client A holds a delegation on
- **THEN** the COMMIT succeeds and A's delegation stays held

#### Scenario: REMOVE the directory refuses
- **GIVEN** client A holds a delegation on a file in a directory whose mode lets client B only read and search it
- **WHEN** B removes the file
- **THEN** B gets NFS4ERR_ACCESS and A's delegation stays held

### Requirement: The holder writes back during its recall
While a delegation is being recalled, its holder's WRITE and other changes to the file SHALL go ahead rather than get NFS4ERR_DELAY, so that the holder can flush its cached data and return the delegation. From the holder's first such write to the return, a process on the NAS that opens the file for writing SHALL no longer be held up. Linux builds only.

#### Scenario: Holder flushes during the recall
- **GIVEN** client A's delegation on a file is being recalled because client B renamed it
- **WHEN** A sends WRITE to the file before DELEGRETURN
- **THEN** the WRITE succeeds
